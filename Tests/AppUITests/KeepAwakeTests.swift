import Foundation
import Testing
import IOKit.pwr_mgt
@testable import AppUI

@Test @MainActor func keepAwakeHoldsASystemAssertionOnExternalPowerUntilStopped() throws {
    let controller = KeepAwake(observeSystem: false, isOnAC: { true })
    defer { controller.stop() }
    #expect(controller.error == nil && !controller.onBattery)
    let id = try #require(controller.assertionID)
    let properties = try #require(IOPMAssertionCopyProperties(id)?.takeRetainedValue() as NSDictionary?)
    #expect(properties[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep)
    #expect(properties[kIOPMAssertionLevelKey] as? Int == Int(kIOPMAssertionLevelOn))
    controller.refreshPowerState()
    #expect(controller.assertionID == id)
    controller.stop()
    #expect(controller.assertionID == nil)
    #expect(IOPMAssertionCopyProperties(id) == nil)
}

@Test @MainActor func keepAwakeReleasesAssertionWhenOwnerIsDestroyed() throws {
    var controller: KeepAwake? = KeepAwake(observeSystem: false, isOnAC: { true })
    let id = try #require(controller?.assertionID)
    controller = nil
    #expect(IOPMAssertionCopyProperties(id) == nil)
}

@Test @MainActor func keepAwakePausesOnBatteryAndResumesOnExternalPower() throws {
    var acPower = false
    let controller = KeepAwake(observeSystem: false, isOnAC: { acPower })
    defer { controller.stop() }
    #expect(controller.onBattery && controller.assertionID == nil)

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
