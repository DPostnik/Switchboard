import Foundation
import Testing
@testable import AppCore

/// `app-identity.json` is the source of the names; `AppIdentity` repeats it as compile-time constants.
@Suite struct AppIdentitySyncTests {
    private struct Identity: Decodable {
        let display: [String: String]
        let stableIds: [String: String]
    }

    @Test func constantsEqualTheIdentityFile() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let identity = try JSONDecoder().decode(Identity.self, from: Data(contentsOf: root.appendingPathComponent("app-identity.json")))
        #expect(identity.display == [
            "name": AppIdentity.displayName,
            "executableName": AppIdentity.executableName,
            "bundleName": AppIdentity.bundleName,
            "webTitle": AppIdentity.webTitle,
            "webShortName": AppIdentity.webShortName,
            "extensionName": AppIdentity.extensionName,
            "extensionNameRu": AppIdentity.extensionNameRu,
            "webDomain": AppIdentity.webDomain,
        ])
        #expect(identity.stableIds == [
            "swiftPackageName": AppIdentity.swiftPackageName,
            "swiftProductName": AppIdentity.swiftProductName,
            "bundleId": AppIdentity.bundleID,
            "logSubsystem": AppIdentity.logSubsystem,
            "dataDirName": AppIdentity.dataDirName,
            "legacyDataDirName": AppIdentity.legacyDataDirName,
            "sandboxDirName": AppIdentity.sandboxDirName,
            "cachesDirName": AppIdentity.cachesDirName,
            "legacyCachesDirName": AppIdentity.legacyCachesDirName,
            "logsDirName": AppIdentity.logsDirName,
            "worktreesDirName": AppIdentity.worktreesDirName,
            "worktreeBranchPrefix": AppIdentity.worktreeBranchPrefix,
            "nativeMessagingHost": AppIdentity.nativeMessagingHost,
            "mcpPrefix": AppIdentity.mcpPrefix,
            "envPrefix": AppIdentity.envPrefix,
            "keychainPrefix": AppIdentity.keychainPrefix,
            "mobileRemoteKeychainService": AppIdentity.mobileRemoteKeychainService,
            "restartNotification": AppIdentity.restartNotification,
            "legacyRestartNotification": AppIdentity.legacyRestartNotification,
            "legacyPreferencesDomain": AppIdentity.legacyPreferencesDomain,
            "claudeSessionsDir": AppIdentity.claudeSessionsDir,
            "browserIpcPrefix": AppIdentity.browserIpcPrefix,
        ])
    }

    @Test func identitySourcesAreAppCode() {
        #expect(RunningBuild.isAppCode("app-identity.json"))
        #expect(RunningBuild.isAppCode("scripts/app_identity.py"))
    }

    @Test func appKeychainItemsAreNeverGranted() {
        for service in [AppIdentity.mobileRemoteKeychainService, AppIdentity.keychainWebPushService,
                        AppIdentity.keychainBrowserImportPolicyService, AppIdentity.keychainDirectRemoteService,
                        AppIdentity.keychainBridgeService] {
            #expect(KeychainItemRule.reserved.contains(service))
            #expect(KeychainItemRule.checked(.init(service: service)) == .failure(.reserved), "\(service)")
        }
    }
}
