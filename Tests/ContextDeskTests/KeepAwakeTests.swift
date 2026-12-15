import Foundation
import Testing
import IOKit.pwr_mgt
@testable import ContextDesk

@Test @MainActor func keepAwakeOwnsRealSystemAssertionAndRestoresPreference() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("keep-awake.json")
    let controller = KeepAwake(file: file, observeSystem: false, isOnAC: { true })
    defer { controller.stop() }
    #expect(!controller.enabled)
    #expect(controller.assertionID == nil)
    controller.setEnabled(true)
    #expect(controller.error == nil)
    #expect(controller.enabled)
    let id = try #require(controller.assertionID)
    let properties = try #require(IOPMAssertionCopyProperties(id)?.takeRetainedValue() as NSDictionary?)
    #expect(properties[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep)
    #expect(properties[kIOPMAssertionLevelKey] as? Int == Int(kIOPMAssertionLevelOn))
    controller.setEnabled(true)
    #expect(controller.assertionID == id)
    controller.stop()
    #expect(controller.assertionID == nil)
    #expect(IOPMAssertionCopyProperties(id) == nil)
    #expect(controller.enabled) // Quitting preserves the next-launch preference.

    let restored = KeepAwake(file: file, observeSystem: false, isOnAC: { true })
    defer { restored.stop() }
    #expect(restored.enabled)
    #expect(restored.assertionID != nil)
    restored.setEnabled(false)
    #expect(restored.error == nil)
    #expect(restored.assertionID == nil)
    let disabled = KeepAwake(file: file, observeSystem: false, isOnAC: { true })
    #expect(!disabled.enabled)
    #expect(disabled.assertionID == nil)
}

@Test @MainActor func keepAwakeRejectsCorruptPreferencesAndRollsBackUnsavedActivation() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("keep-awake.json")
    try Data("invalid".utf8).write(to: file)
    let corrupt = KeepAwake(file: file)
    #expect(!corrupt.enabled)
    #expect(corrupt.error != nil)
    #expect(corrupt.assertionID == nil)
    corrupt.setEnabled(true)
    #expect(corrupt.error == nil)
    corrupt.setEnabled(false)
    #expect(corrupt.error == nil)

    // A file cannot be the parent directory of a preference file.
    let unwritable = KeepAwake(file: file.appendingPathComponent("child.json"))
    defer { unwritable.stop() }
    unwritable.setEnabled(true)
    #expect(unwritable.error != nil)
    #expect(!unwritable.enabled)
    #expect(unwritable.assertionID == nil)
}

@Test @MainActor func keepAwakeReleasesAssertionWhenOwnerIsDestroyed() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    var controller: KeepAwake? = KeepAwake(file: folder.appendingPathComponent("keep-awake.json"), observeSystem: false, isOnAC: { true })
    controller?.setEnabled(true)
    let id = try #require(controller?.assertionID)
    controller = nil
    #expect(IOPMAssertionCopyProperties(id) == nil)
}

@Test @MainActor func keepAwakePausesOnBatteryAndResumesOnExternalPower() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    var acPower = false
    let controller = KeepAwake(file: folder.appendingPathComponent("keep-awake.json"), observeSystem: false, isOnAC: { acPower })
    defer { controller.stop() }
    controller.setEnabled(true)
    #expect(controller.enabled && controller.onBattery)
    #expect(controller.assertionID == nil)

    acPower = true
    controller.refreshPowerState()
    #expect(!controller.onBattery)
    let id = try #require(controller.assertionID)
    #expect(IOPMAssertionCopyProperties(id) != nil)

    acPower = false
    controller.refreshPowerState()
    #expect(controller.onBattery && controller.assertionID == nil)
    #expect(IOPMAssertionCopyProperties(id) == nil)
}

@Test @MainActor func keepAwakeAllowOnBatteryTogglesLivePersistsAndLoadsLegacyFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("keep-awake.json")

    // Legacy boolean file decodes with allowOnBattery = false.
    try Data("true".utf8).write(to: file)
    let controller = KeepAwake(file: file, observeSystem: false, isOnAC: { false })
    defer { controller.stop() }
    #expect(controller.enabled)
    #expect(!controller.allowOnBattery)
    #expect(controller.onBattery)
    #expect(controller.assertionID == nil)

    // Enabling on battery immediately acquires an assertion on the fly.
    controller.setAllowOnBattery(true)
    #expect(controller.error == nil)
    #expect(controller.allowOnBattery)
    let id = try #require(controller.assertionID)
    #expect(IOPMAssertionCopyProperties(id) != nil)
    controller.stop()

    // Persisted preference restores both enabled and allowOnBattery on battery.
    let restored = KeepAwake(file: file, observeSystem: false, isOnAC: { false })
    defer { restored.stop() }
    #expect(restored.enabled)
    #expect(restored.allowOnBattery)
    let restoredID = try #require(restored.assertionID)
    #expect(IOPMAssertionCopyProperties(restoredID) != nil)

    // Disabling allowOnBattery immediately releases the assertion while on battery.
    restored.setAllowOnBattery(false)
    #expect(restored.error == nil)
    #expect(!restored.allowOnBattery)
    #expect(restored.assertionID == nil)
    #expect(IOPMAssertionCopyProperties(restoredID) == nil)
}
