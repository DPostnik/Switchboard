import Foundation
import os
import Testing
@testable import AppCore

private final class RemoteAuthFixture: @unchecked Sendable {
    let lock = NSLock()
    var saved: Data?
    var refreshes = 0
    var failRefresh = false
    /// The transport fails the refresh with this error instead of an answer, then signals `refreshErrorSent`.
    var refreshError: URLError?
    let refreshErrorSent = DispatchSemaphore(value: 0)
    var failStorage = false
    var writes: [Data?] = []
    var submitStatus = 201
    var submits = 0
    var deviceStatus = 200
    var deviceReads = 0
    /// Schema version functions the fixture project has (`remote_settings_version` and the like); the others answer 404.
    var versions: [String: Int] = [:]
    var versionRequests: [String] = []
    func respond(_ request: URLRequest) -> (Int, Data) {
        if request.url!.path.contains("/rpc/"), request.url!.lastPathComponent.hasSuffix("_version") {
            let name = request.url!.lastPathComponent
            return lock.withLock {
                versionRequests.append(name)
                return versions[name].map { (200, Data(String($0).utf8)) } ?? (404, Data())
            }
        }
        if request.httpMethod == "POST" && request.url!.path.hasSuffix("/remote_commands") {
            return lock.withLock { submits += 1; return (submitStatus, Data()) }
        }
        if request.url!.path.contains("/token") {
            let refresh = request.url!.query!.contains("refresh_token")
            if refresh { lock.withLock { refreshes += 1 }; Thread.sleep(forTimeInterval: 0.1) }
            if refresh && failRefresh { return (503, Data()) }
            return (200, try! JSONSerialization.data(withJSONObject: [
                "access_token": refresh ? "new" : "old", "refresh_token":"fixture-refresh",
                "expires_at": refresh ? Date().timeIntervalSince1970 + 3600 : 0,
                "user":["id":"11111111-1111-1111-1111-111111111111"]
            ]))
        }
        return lock.withLock { deviceReads += 1; return (deviceStatus, Data("[]".utf8)) }
    }
    func waitForRefreshError() {
        _ = refreshErrorSent.wait(timeout: .now() + 5)
        Thread.sleep(forTimeInterval: 0.1)
    }
    var storage: RemoteSessionStorage {
        RemoteSessionStorage(read: { _ in self.lock.withLock { self.saved } }, write: { data, _ in
            try self.lock.withLock {
                if data != nil && self.failStorage && self.refreshes > 0 { throw RemoteFailure.keychain(-25293) }
                self.writes.append(data)
                self.saved = data
            }
        })
    }
}
private final class AuthFixtureRegistry: @unchecked Sendable {
    let lock = NSLock()
    var entries: [String: RemoteAuthFixture] = [:]
    func get(_ host: String) -> RemoteAuthFixture? { lock.withLock { entries[host] } }
    func set(_ host: String, _ value: RemoteAuthFixture?) { lock.withLock { entries[host] = value } }
}
private final class AuthURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = AuthFixtureRegistry()
    override class func canInit(with request: URLRequest) -> Bool { registry.get(request.url!.host!) != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // URLSession can deliver a cancelled request after its test has torn
        // down the registry. This is an expected sign-out race, not a fixture.
        guard let fixture = Self.registry.get(request.url!.host!) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return
        }
        let (code, data) = fixture.respond(request)
        if request.url!.query?.contains("grant_type=refresh_token") == true, let error = fixture.lock.withLock({ fixture.refreshError }) {
            client?.urlProtocol(self, didFailWithError: error)
            fixture.refreshErrorSent.signal(); return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
private func fixtureAPI(_ fixture: RemoteAuthFixture, host: String) throws -> RemoteAPI {
    AuthURLProtocol.registry.set(host, fixture)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AuthURLProtocol.self]
    return try RemoteAPI(url: "https://" + host, key: "sb_publishable_fixture",
                         transport: URLSession(configuration: configuration), storage: fixture.storage)
}

@Test func remoteRESTAndSocketShareOnePersistedTokenRefresh() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    async let devices = api.devices()
    async let token = api.realtimeCredentials()
    let (_, credentials) = try await (devices, token)
    #expect(credentials.token == "new")
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
    let saved = try #require(fixture.lock.withLock { fixture.saved })
    #expect((try JSONSerialization.jsonObject(with: saved) as? [String: Any])?["access_token"] as? String == "new")
    let writes = fixture.lock.withLock { fixture.writes }
    #expect(writes.count == 3)
    #expect(writes[1] == Data())
    #expect(writes.allSatisfy { $0 != nil })
}

@Test func remoteAmbiguousRefreshIsNeverRetried() async throws {
    let fixture = RemoteAuthFixture(); fixture.failRefresh = true
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    for _ in 0..<2 {
        do { _ = try await api.realtimeCredentials(); Issue.record("Expected signed out") }
        catch RemoteFailure.signedOut {}
    }
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
    #expect(fixture.lock.withLock { fixture.saved } == Data())
    let restored = try fixtureAPI(fixture, host: host)
    do { _ = try await restored.realtimeCredentials(); Issue.record("An uncertain refresh was restored") }
    catch RemoteFailure.signedOut {}
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
}

@Test func remoteSignOutDuringRefreshCannotRestoreSession() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    let task = Task { try await api.realtimeCredentials() }
    for _ in 0..<100 {
        if fixture.lock.withLock({ fixture.refreshes > 0 }) { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    try await api.signOut()
    do { _ = try await task.value; Issue.record("A signed-out refresh completed") }
    catch RemoteFailure.signedOut {}
    #expect(fixture.lock.withLock { fixture.saved } == nil)
    do { _ = try await api.owner(); Issue.record("Signed out API has an owner") }
    catch RemoteFailure.signedOut {}
}

private func accessToken(_ data: Data?) throws -> String? {
    try (JSONSerialization.jsonObject(with: #require(data)) as? [String: Any])?["access_token"] as? String
}

@Test(arguments: [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost])
func remoteRefreshThatNeverLeftTheMacKeepsTheSession(code: URLError.Code) async throws {
    let fixture = RemoteAuthFixture(); fixture.refreshError = URLError(code)
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    do { _ = try await api.realtimeCredentials(); Issue.record("Expected a network error") }
    catch let error as URLError { #expect(error.code == code) }
    let writes = fixture.lock.withLock { fixture.writes }
    #expect(writes.count == 3 && writes[1] == Data())
    #expect(try accessToken(writes[2]) == "old")
    #expect(try await api.owner() == "11111111-1111-1111-1111-111111111111")

    fixture.lock.withLock { fixture.refreshError = nil }
    #expect(try await api.realtimeCredentials().token == "new")
    #expect(fixture.lock.withLock { fixture.refreshes } == 2)
    #expect(try accessToken(fixture.lock.withLock { fixture.saved }) == "new")
}

@Test(arguments: [URLError.Code.timedOut, .networkConnectionLost])
func remoteRefreshThatMayHaveBeenSentStaysSignedOut(code: URLError.Code) async throws {
    let fixture = RemoteAuthFixture(); fixture.refreshError = URLError(code)
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    do { _ = try await api.realtimeCredentials(); Issue.record("Expected signed out") }
    catch RemoteFailure.signedOut {}
    #expect(fixture.lock.withLock { fixture.saved } == Data())
}

private extension RemoteAPI {
    /// Holds the actor until the transport has failed the refresh, so the sign-out runs before the refresh handles that error.
    func signOut(afterErrorOf fixture: RemoteAuthFixture) async throws {
        fixture.waitForRefreshError()
        try await signOut()
    }
}

@Test func remoteSignOutDuringUnsentRefreshCannotRestoreSession() async throws {
    let fixture = RemoteAuthFixture(); fixture.refreshError = URLError(.notConnectedToInternet)
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    let task = Task { try await api.realtimeCredentials() }
    for _ in 0..<500 {
        if fixture.lock.withLock({ fixture.refreshes > 0 }) { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    try await api.signOut(afterErrorOf: fixture)
    do { _ = try await task.value; Issue.record("A signed-out refresh completed") }
    catch RemoteFailure.signedOut {}
    #expect(fixture.lock.withLock { fixture.saved } == nil)
    do { _ = try await api.owner(); Issue.record("Signed out API has an owner") }
    catch RemoteFailure.signedOut {}
}

@Test func remoteRefreshStorageFailureIsPreservedForAllWaiters() async throws {
    let fixture = RemoteAuthFixture(); fixture.failStorage = true
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    let tasks = (0..<2).map { _ in Task { try await api.realtimeCredentials() } }
    for task in tasks {
        do { _ = try await task.value; Issue.record("A token escaped failed persistence") }
        catch RemoteFailure.keychain(let code) { #expect(code == -25293) }
    }
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
}

@Test func remoteRestoredIdentityDoesNotRefreshBeforeNetworkIsAvailable() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    let restored = try fixtureAPI(fixture, host: host)
    #expect(try await restored.owner() == "11111111-1111-1111-1111-111111111111")
    #expect(fixture.lock.withLock { fixture.refreshes } == 0)
}

@Test func remoteRefreshRequiresPersistedInvalidationBeforeSending() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let initial = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await initial.signIn(email: "fixture", password: "fixture")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AuthURLProtocol.self]
    let storage = fixture.storage
    let api = try RemoteAPI(url: "https://" + host, key: "sb_publishable_fixture",
                            transport: URLSession(configuration: configuration),
                            storage: RemoteSessionStorage(read: storage.read, write: { data, account in
        if data == Data() { throw RemoteFailure.keychain(-25293) }
        try storage.write(data, account)
    }))
    do { _ = try await api.realtimeCredentials(); Issue.record("Refresh escaped failed invalidation") }
    catch RemoteFailure.keychain(let code) { #expect(code == -25293) }
    #expect(fixture.lock.withLock { fixture.refreshes } == 0)
}

@Test func remoteRefusedTokenIsRefreshedByTheNextRequestAndNeverRetried() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    _ = try await api.devices()
    fixture.lock.withLock { fixture.deviceStatus = 401 }
    do { _ = try await api.devices(); Issue.record("Expected 401") }
    catch RemoteFailure.request(401) {}
    #expect(fixture.lock.withLock { fixture.deviceReads } == 2)
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
    fixture.lock.withLock { fixture.deviceStatus = 200 }
    _ = try await api.devices()
    #expect(fixture.lock.withLock { fixture.refreshes } == 2)
}

@Test func remoteLockedKeychainBeforeARefreshKeepsTheSession() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let initial = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await initial.signIn(email: "fixture", password: "fixture")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AuthURLProtocol.self]
    let storage = fixture.storage, locked = OSAllocatedUnfairLock(initialState: true)
    let api = try RemoteAPI(url: "https://" + host, key: "sb_publishable_fixture",
                            transport: URLSession(configuration: configuration),
                            storage: RemoteSessionStorage(read: storage.read, write: { data, account in
        if locked.withLock({ $0 }) { throw RemoteFailure.keychain(errSecInteractionNotAllowed) }
        try storage.write(data, account)
    }))
    for _ in 0..<2 {
        do { _ = try await api.realtimeCredentials(); Issue.record("Refresh escaped a locked Keychain") }
        catch RemoteFailure.keychain(let code) { #expect(code == errSecInteractionNotAllowed) }
    }
    #expect(fixture.lock.withLock { fixture.refreshes } == 0)
    locked.withLock { $0 = false }
    #expect(try await api.realtimeCredentials().token == "new")
    #expect(fixture.lock.withLock { fixture.refreshes } == 1)
}

@Test func remoteSubmitReportsOnlyProvenNonStorage() async throws {
    let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString,
                                chat: UUID().uuidString, kind: "send", text: "Fixture")
    for (code, notStored) in [(400, true), (401, true), (403, true), (408, false), (500, false), (504, false)] {
        let fixture = RemoteAuthFixture(); fixture.submitStatus = code
        let host = UUID().uuidString.lowercased() + ".invalid"
        let api = try fixtureAPI(fixture, host: host)
        defer { AuthURLProtocol.registry.set(host, nil) }
        try await api.signIn(email: "fixture", password: "fixture")
        do { try await api.submit(command); Issue.record("Expected a failure for \(code)") }
        catch let failure as RemoteNotStored {
            #expect(notStored, "Status \(code) must stay unknown")
            guard case RemoteFailure.request(code) = failure.cause else { Issue.record("Wrong cause for \(code)"); continue }
        } catch {
            #expect(!notStored, "Status \(code) proves nothing was stored")
        }
    }
}

@Test func remoteSubmitConflictMeansTheCommandIsStored() async throws {
    let fixture = RemoteAuthFixture(); fixture.submitStatus = 409
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    try await api.submit(RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString,
                                       chat: UUID().uuidString, kind: "send", text: "Fixture"))
}

@Test func remoteSubmitWithoutSessionNeverSends() async throws {
    let fixture = RemoteAuthFixture(); fixture.failRefresh = true
    let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    do {
        try await api.submit(RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString,
                                           chat: UUID().uuidString, kind: "send", text: "Fixture"))
        Issue.record("Expected not stored")
    } catch let failure as RemoteNotStored {
        guard case RemoteFailure.signedOut = failure.cause else { Issue.record("Wrong cause"); return }
    }
    #expect(fixture.lock.withLock { fixture.submits } == 0)
}

@Test func remotePreflightChecksEverySchemaTheCommandNeedsAndNothingElse() async throws {
    let fixture = RemoteAuthFixture(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try fixtureAPI(fixture, host: host)
    defer { AuthURLProtocol.registry.set(host, nil) }
    try await api.signIn(email: "fixture", password: "fixture")
    let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString
    let send = RemoteCommand(owner: owner, device: device, project: project, chat: "c", kind: "send", text: "hi")
    let queue = RemoteCommand.queue(owner: owner, device: device, project: project, chat: "c", text: "next")
    let answer = RemoteCommand.answer(owner: owner, device: device, project: project, chat: "c", interaction: UUID().uuidString, answers: ["q": "A"])
    let seen = RemoteChatSettings(options: RemoteChatOptions(model: "m"), projectAccess: .standard, canEdit: true)
    let role = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c", options: RemoteChatOptions(model: "m", role: "reader"), expected: seen)
    // An older cloud schema: plain sends pass, the new kinds and role choices are refused before anything is stored.
    try await api.preflight(send)
    for command in [queue, answer, role] {
        do { try await api.preflight(command); Issue.record("Expected interactionSetup for \(command.kind)") }
        catch RemoteFailure.interactionSetup {}
        catch RemoteFailure.settingsSetup { #expect(command.kind == "configure") }
    }
    #expect(fixture.lock.withLock { fixture.submits } == 0)
    #expect(try await api.supportsInteractions() == false)
    fixture.lock.withLock { fixture.versions = ["remote_settings_version": 1, "remote_interactions_version": 1]; fixture.versionRequests = [] }
    for command in [queue, answer, role] { try await api.preflight(command) }
    #expect(fixture.lock.withLock { fixture.versionRequests } == ["remote_interactions_version", "remote_interactions_version", "remote_settings_version", "remote_interactions_version"])
    // An invalid command fails before any request.
    var broken = queue; broken.text = " "
    await #expect(throws: RemoteFailure.self) { try await api.preflight(broken) }
}

@Test func remoteHandoffCommandsValidateAndRejectInvalidPayloads() throws {
    let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString, target = UUID().uuidString
    let dismiss = RemoteCommand.dismissHandoff(owner: owner, device: device, project: project, chat: "chat-1", proposalID: "handoff_1-abc")
    #expect(dismiss.kind == "queue")
    #expect(RemoteCommand.isQueueControlText(dismiss.text))
    try dismiss.validate()
    #expect(try dismiss.handoffDismissID() == "handoff_1-abc")

    var badDismiss = dismiss; badDismiss.text = RemoteCommand.handoffDismissPrefix + "../escape"
    #expect(throws: RemoteFailure.self) { try badDismiss.validate() }
    var dismissWithTurn = dismiss; dismissWithTurn.turn = "turn-1"
    #expect(throws: RemoteFailure.self) { try dismissWithTurn.validate() }

    let payload = RemoteHandoffLaunch(id: "handoff_1-abc", project: target, agent: RemoteModelOption.claudeAgent,
                                      role: "developer", title: "Follow up", prompt: "Implement feature", worktree: true)
    let launch = try RemoteCommand.launchHandoff(owner: owner, device: device, project: project, chat: "chat-1", payload: payload)
    #expect(launch.kind == "queue")
    #expect(RemoteCommand.isQueueControlText(launch.text))
    try launch.validate()
    #expect(try launch.handoffLaunchPayload() == payload)

    var badJSON = launch; badJSON.text = RemoteCommand.handoffLaunchPrefix + "{not-json"
    #expect(throws: RemoteFailure.self) { try badJSON.validate() }
    #expect(throws: RemoteFailure.self) {
        try RemoteCommand.launchHandoff(owner: owner, device: device, project: project, chat: "chat-1",
                                        payload: RemoteHandoffLaunch(id: "handoff-1", project: "not-a-uuid", agent: "codex", title: "T", prompt: "P"))
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteCommand.launchHandoff(owner: owner, device: device, project: project, chat: "chat-1",
                                        payload: RemoteHandoffLaunch(id: "handoff-1", project: target, agent: "codex", title: "   ", prompt: "P"))
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteCommand.launchHandoff(owner: owner, device: device, project: project, chat: "chat-1",
                                        payload: RemoteHandoffLaunch(id: "handoff-1", project: target, agent: "codex",
                                                                     title: "T", prompt: String(repeating: "a", count: RemoteHandoffProposal.maximumPromptBytes + 1)))
    }
}
