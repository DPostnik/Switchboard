import AppKit
import AppCore
import IOKit.pwr_mgt
import IOKit.ps

/// Keeps the Mac awake while the app runs on external power, so remote access and agents stay available.
/// One process-owned assertion, paused on system sleep and on battery power to avoid overnight drain.
@MainActor final class KeepAwake {
    private(set) var onBattery = false
    private(set) var error: String?
    private(set) var assertionID: IOPMAssertionID?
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

    init(observeSystem: Bool = Bundle.main.bundleURL.pathExtension == "app",
         isOnAC: @escaping () -> Bool = KeepAwake.isOnACPower) {
        self.isOnAC = isOnAC
        refreshPowerState()
        if observeSystem { observePowerAndSleep() }
    }

    func refreshPowerState() {
        onBattery = !isOnAC()
        do { try syncAssertion(); error = nil }
        catch { report(error) }
    }

    func stop() {
        removeObservers()
        do { try release() } catch { report(error) }
    }

    private func syncAssertion() throws {
        if !onBattery && !sleeping {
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
    private func report(_ failure: Error) {
        let code = (failure as? PowerError)?.code ?? IOReturn((failure as NSError).code)
        error = "Sleep prevention failed with code \(code)"
        AppLog.lifecycle.error("Sleep prevention failed with code \(code, privacy: .public)")
    }

    deinit {
        if let assertionID { IOPMAssertionRelease(assertionID) }
    }
}
