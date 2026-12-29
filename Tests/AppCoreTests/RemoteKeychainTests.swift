import Foundation
import Security
import Testing
@testable import AppCore

@Test func remoteKeychainPreservesFailureCodesInsteadOfRequestingSignIn() throws {
    try RemoteVault.check(errSecSuccess)
    try RemoteVault.check(errSecItemNotFound, missingAllowed: true)
    for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecMissingEntitlement, errSecItemNotFound] {
        do {
            try RemoteVault.check(status)
            Issue.record("Expected a Keychain failure")
        } catch RemoteFailure.keychain(let actual) {
            #expect(actual == status)
        }
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteVault.check(errSecAuthFailed, missingAllowed: true)
    }
}

@Test func remoteKeychainRecoveryCopyIncludesCodeInBothLanguages() {
    let russian = RemoteFailure.keychainDescription(-25293, language: .russian)
    let english = RemoteFailure.keychainDescription(-25293, language: .english)
    #expect(russian.contains("-25293") && russian.contains("Связке ключей"))
    #expect(english.contains("-25293") && english.contains("Keychain"))
    #expect(!english.contains("Sign in to Supabase again"))
}

@Test @MainActor func keychainOffMainRunsOffMainThreadFromMainActor() async throws {
    let ranOnMain = await KeychainOffMain.run { Thread.isMainThread }
    #expect(!ranOnMain)

    enum SampleError: Error, Equatable { case boom }
    do {
        let _: Int = try await KeychainOffMain.run { throw SampleError.boom }
        Issue.record("Expected thrown error")
    } catch let error as SampleError {
        #expect(error == .boom)
    }
}

@Test @MainActor func remoteAPIDefersKeychainReadOffMainActor() async throws {
    final class Probe: @unchecked Sendable {
        let lock = NSLock()
        var readCount = 0
        var readOnMain = true
    }
    let probe = Probe()
    let sessionJSON = try JSONSerialization.data(withJSONObject: [
        "access_token": "tok",
        "refresh_token": "ref",
        "expires_at": Date().timeIntervalSince1970 + 3600,
        "user": ["id": "user-123"],
    ])
    let storage = RemoteSessionStorage(
        read: { _ in
            probe.lock.withLock {
                probe.readCount += 1
                probe.readOnMain = Thread.isMainThread
            }
            return sessionJSON
        },
        write: { _, _ in }
    )
    // Constructing RemoteAPI on @MainActor must not touch Keychain synchronously.
    let api = try RemoteAPI(url: "https://example.invalid", key: "sb_publishable_fixture", storage: storage)
    #expect(probe.lock.withLock { probe.readCount } == 0)

    // First async use reads Keychain off the main thread.
    let owner = try await api.owner()
    #expect(owner == "user-123")
    #expect(probe.lock.withLock { probe.readCount == 1 && !probe.readOnMain })
}
