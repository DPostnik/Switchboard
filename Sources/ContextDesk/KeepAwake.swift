import AppKit
import ContextCore
import ContextTranscript
import SwiftUI
import IOKit.pwr_mgt
import IOKit.ps

/// One process-owned assertion, paused on system sleep and optionally on battery power to avoid overnight drain.
@MainActor final class KeepAwake: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var allowOnBattery = false
    @Published private(set) var onBattery = false
    @Published private(set) var error: String?
    private(set) var assertionID: IOPMAssertionID?
    private let file: URL
    private let isOnAC: () -> Bool
    private var sleeping = false
    private let observers = ObserverBox()

    private struct Preference: Codable, Equatable {
        var enabled: Bool
        var allowOnBattery: Bool
    }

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
                let data = try Data(contentsOf: file)
                let decoder = JSONDecoder()
                if let preference = try? decoder.decode(Preference.self, from: data) {
                    enabled = preference.enabled
                    allowOnBattery = preference.allowOnBattery
                } else {
                    enabled = try decoder.decode(Bool.self, from: data)
                    allowOnBattery = false
                }
            }
            try syncAssertion()
        } catch { self.error = Self.failure(error) }
        if observeSystem { observePowerAndSleep() }
    }

    func setEnabled(_ value: Bool) {
        update(enabled: value, allowOnBattery: allowOnBattery)
    }

    func setAllowOnBattery(_ value: Bool) {
        update(enabled: enabled, allowOnBattery: value)
    }

    private func update(enabled newEnabled: Bool, allowOnBattery newAllowOnBattery: Bool) {
        do {
            let previousEnabled = enabled
            let previousAllowOnBattery = allowOnBattery
            enabled = newEnabled
            allowOnBattery = newAllowOnBattery
            onBattery = !isOnAC()
            // Apply before saving so failed activation never looks successful.
            do {
                try syncAssertion()
            } catch {
                enabled = previousEnabled
                allowOnBattery = previousAllowOnBattery
                throw error
            }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(Preference(enabled: enabled, allowOnBattery: allowOnBattery))
                    .write(to: file, options: .atomic)
            } catch {
                enabled = previousEnabled
                allowOnBattery = previousAllowOnBattery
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
        if enabled && (!onBattery || allowOnBattery) && !sleeping {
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
        VStack(alignment: .leading, spacing: .ui(6)) {
            Toggle(L10n.text("Не давать Mac засыпать", "Keep Mac awake"),
                   isOn: Binding(get: { controller.enabled }, set: { controller.setEnabled($0) }))
                .toggleStyle(.switch).pointingHandCursor()
            if controller.enabled {
                Toggle(L10n.text("Также при питании от батареи", "Also on battery power"),
                       isOn: Binding(get: { controller.allowOnBattery }, set: { controller.setAllowOnBattery($0) }))
                    .toggleStyle(.switch).pointingHandCursor()
            }
            Text(controller.allowOnBattery
                 ? L10n.text(
                    "Пока Switchboard открыт, Mac не уходит в сон от бездействия, в том числе на батарее. Расход заряда может увеличиться. Закрытие крышки и ручной сон работают как обычно.",
                    "While Switchboard runs, your Mac stays awake when idle, including on battery power. Battery drain may increase. Closing the lid and manual sleep work as usual.")
                 : L10n.text(
                    "Пока Switchboard открыт и подключена зарядка, Mac не уходит в сон от бездействия. На батарее и при закрытой крышке сон работает как обычно.",
                    "While Switchboard runs on external power, your Mac stays awake when idle. Battery power and closing the lid work as usual."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            if let error = controller.error {
                HStack(spacing: .ui(8)) {
                    Text(error).font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                    Button(L10n.text("Повторить", "Retry")) { controller.setEnabled(controller.enabled) }
                        .buttonStyle(DeskButtonStyle(compact: true))
                }
            } else if controller.enabled && controller.onBattery && !controller.allowOnBattery {
                Text(L10n.text("Сейчас приостановлено (работа от батареи).", "Paused right now (on battery)."))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            } else if controller.assertionID != nil {
                Text(controller.onBattery
                     ? L10n.text("Защита от автоматического сна активна (от батареи).", "Automatic sleep prevention is active (on battery).")
                     : L10n.text("Защита от автоматического сна активна.", "Automatic sleep prevention is active."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.positive)
            }
        }
    }
}
