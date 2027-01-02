@_spi(NativeProtocol) import CodexAdapter
import AgentContract
import Foundation
import Testing
import TestSupport
import AppCore
import DirectRemote
@testable import AppUI

@Test @MainActor func remoteHostReusesAuthenticationAcrossDisableAndReenable() async throws {
    var constructions = 0
    let host = MobileRemoteHost(makeClient: { url, key in
        constructions += 1
        return try RemoteAPI(url: url, key: key,
                             storage: RemoteSessionStorage(read: { _ in nil }, write: { _, _ in }))
    })
    host.url = "https://first.invalid"; host.key = "sb_publishable_fixture"
    let first = try host.connectionClient()
    await host.disable()
    #expect(try host.connectionClient() === first)
    #expect(constructions == 1)
    #expect(!host.enabled)

    host.url = "https://second.invalid"
    let second = try host.connectionClient()
    #expect(second !== first)
    host.key = "sb_publishable_other"
    let third = try host.connectionClient()
    #expect(third !== second)
    #expect(constructions == 3)

    host.url = "http://invalid.invalid"
    #expect(throws: RemoteFailure.self) { try host.connectionClient() }
    host.url = "https://second.invalid"
    #expect(try host.connectionClient() !== third)
    #expect(constructions == 5)
}

@Test @MainActor func remoteHostPublishesAtMostOncePerSecondWhileStreaming() {
    #expect(MobileRemoteHost.publicationInterval == .seconds(1))
}

@Test @MainActor func remoteHostPublishesRarelyUntilAPhoneAppearsAndForAnHourAfterIt() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("setup.json"), config = folder.appendingPathComponent("mobile-remote.json")
    let host = MobileRemoteHost(setupFile: file, configFile: config)
    let start = Date()
    // Defaults: quiet publishing on, 30 minutes between updates while no phone was seen.
    #expect(host.quietPublishing && host.quietIntervalMinutes == 30)
    #expect(host.publicationDelay(now: start) == .seconds(1800))
    #expect(host.publicationDelay(immediate: true, now: start) == .seconds(1800))
    host.quietIntervalMinutes = 10
    #expect(host.publicationDelay(now: start) == .seconds(600))
    // A phone in the channel: one-second cadence, and for an hour after it leaves.
    host.notePhonePresence(true, now: start)
    #expect(host.publicationDelay(now: start.addingTimeInterval(5 * 3600)) == .seconds(1))
    #expect(host.publicationDelay(immediate: true, now: start.addingTimeInterval(5 * 3600)) == .zero)
    host.notePhonePresence(false, now: start)
    #expect(host.publicationDelay(now: start.addingTimeInterval(3599)) == .seconds(1))
    #expect(host.publicationDelay(now: start.addingTimeInterval(3601)) == .seconds(600))
    #expect(host.publicationDelay(immediate: true, now: start.addingTimeInterval(3601)) == .seconds(600))
    // A command from the phone opens the window again; a presence report without phones does not.
    host.notePhoneActivity(now: start.addingTimeInterval(7200))
    #expect(host.publicationDelay(now: start.addingTimeInterval(7200 + 3599)) == .seconds(1))
    host.notePhonePresence(false, now: start.addingTimeInterval(4 * 3600))
    #expect(host.publicationDelay(now: start.addingTimeInterval(4 * 3600 + 1)) == .seconds(600))
    // Quiet publishing off: always one second.
    host.quietPublishing = false
    #expect(host.publicationDelay(now: start.addingTimeInterval(9 * 3600)) == .seconds(1))
    #expect(host.publicationDelay(immediate: true, now: start.addingTimeInterval(9 * 3600)) == .zero)
    // Settings persist in the host's configuration and reload; unknown intervals fall back to the default.
    let reloaded = MobileRemoteHost(setupFile: file, configFile: config)
    #expect(!reloaded.quietPublishing && reloaded.quietIntervalMinutes == 10)
    reloaded.quietPublishing = true
    var json = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
    json["quietIntervalMinutes"] = 7
    try JSONSerialization.data(withJSONObject: json).write(to: config)
    let fallback = MobileRemoteHost(setupFile: file, configFile: config)
    #expect(fallback.quietPublishing && fallback.quietIntervalMinutes == 30)
    fallback.quietIntervalMinutes = 30; fallback.quietPublishing = true
}

/// A connected host without a phone; publications are recorded instead of sent, on a clock the test moves.
@MainActor private final class QuietHostBench {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-quiet-" + UUID().uuidString)
    let model: WorkspaceModel
    let host: MobileRemoteHost
    let recorder = PushRecorder()
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    var modes: [MobileRemoteHost.PublishMode] = []
    var clock = Date()
    /// Keeps every publication running until it is cleared or the publication is cancelled.
    var holds = false

    /// The host holds its callbacks weakly here: its last publication can outlive the bench.
    init(recordsModes: Bool = true, realtime: RemoteRealtime? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
        host = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"), configFile: folder.appendingPathComponent("remote.json"))
        let api = try pushAPI(recorder, host: hostName)
        let record: @MainActor (MobileRemoteHost.PublishMode) async throws -> Void = { [weak self] mode in
            self?.modes.append(mode)
            while self?.holds == true { try await Task.sleep(for: .milliseconds(5)) }
        }
        host.attachForTesting(model: model, api: api, realtime: realtime, connectionState: .connected,
                              now: { [weak self] in self?.clock ?? Date() }, publishOverride: recordsModes ? record : nil)
    }
    func close() {
        PushURLProtocol.registry.set(hostName, nil)
        try? FileManager.default.removeItem(at: folder)
    }
    func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate())
    }
    /// Time for a publication that must not start.
    func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }
}

@Test @MainActor func immediatePublicationsWaitQuietlyUntilAPhoneAppears() async throws {
    let bench = try QuietHostBench(); defer { bench.close() }
    bench.host.requestPublication(immediate: true)
    try await bench.settle()
    #expect(bench.host.hasPendingPublication && bench.modes.isEmpty)
    // The mode is decided when the publication runs, not when the change was queued.
    bench.host.notePhonePresence(true)
    bench.host.requestPublication(immediate: true)
    try await bench.wait { bench.modes == [.active] && !bench.host.hasPendingPublication }
    await bench.host.disable()
    #expect(bench.modes == [.active], "Nothing waits, so nothing is flushed")
}

@Test @MainActor func quietSettingsShortenAWaitingPublication() async throws {
    let bench = try QuietHostBench(); defer { bench.close() }
    let host = bench.host
    host.quietIntervalMinutes = 60
    #expect(!host.hasPendingPublication, "A setting alone queues nothing")
    host.requestPublication()
    bench.clock += 4 * 60
    #expect(host.remainingQuietDelay() == .seconds(56 * 60))
    host.quietIntervalMinutes = 30
    #expect(host.remainingQuietDelay() == .seconds(26 * 60))
    bench.clock += 51 * 60
    #expect(host.remainingQuietDelay() == .zero)
    try await bench.settle()
    #expect(bench.modes.isEmpty)
    host.quietIntervalMinutes = 10
    try await bench.wait { bench.modes == [.quiet] && !host.hasPendingPublication }
    #expect(host.remainingQuietDelay() == .seconds(600), "The next change waits from its own start")

    host.requestPublication(immediate: true)
    host.quietPublishing = false
    try await bench.wait { bench.modes == [.quiet, .active] }
}

@Test @MainActor func aNewConnectionPublishesAgainOnlyForAChangeDuringItsSync() async throws {
    let bench = try QuietHostBench(); defer { bench.close() }
    let host = bench.host
    host.connectionChanged(.syncing); host.connectionChanged(.connected)
    #expect(!host.hasPendingPublication)
    host.connectionChanged(.syncing)
    host.requestPublication()
    #expect(!host.hasPendingPublication)
    host.connectionChanged(.connected)
    #expect(host.hasPendingPublication)
    host.connectionChanged(.connecting)
    #expect(!host.hasPendingPublication)
    // A change noted by a connection that failed belongs to the sync of the next one.
    host.connectionChanged(.syncing); host.requestPublication(); host.connectionChanged(.retrying)
    host.connectionChanged(.syncing); host.connectionChanged(.connected)
    #expect(!host.hasPendingPublication && bench.modes.isEmpty)
}

@Test @MainActor func stoppingFlushesAWaitingChangeOnce() async throws {
    let bench = try QuietHostBench(); defer { bench.close() }
    bench.host.requestPublication()
    bench.holds = true
    let stop = Task { await bench.host.disable() }
    try await bench.wait { bench.modes == [.flush] }
    // A change during the flush neither cancels it nor starts another publication.
    bench.host.requestPublication(immediate: true)
    bench.host.quietPublishing = false
    #expect(bench.host.enabled && bench.host.transitioning && !bench.host.hasPendingPublication)
    bench.holds = false
    await stop.value
    #expect(bench.modes == [.flush] && !bench.host.enabled && !bench.host.transitioning)

    let sleeper = try QuietHostBench(); defer { sleeper.close() }
    sleeper.host.requestPublication()
    sleeper.host.systemWillSleep()
    #expect(!sleeper.host.hasPendingPublication && sleeper.host.activity == nil)
    try await sleeper.wait { sleeper.modes == [.flush] }
    sleeper.host.requestPublication(immediate: true)
    await sleeper.host.disable()
    #expect(sleeper.modes == [.flush])
}

@Test @MainActor func aStuckFlushDoesNotHoldTheStop() async throws {
    let bench = try QuietHostBench(); defer { bench.close() }
    bench.host.requestPublication()
    bench.holds = true
    let began = ContinuousClock.now
    await bench.host.disable()
    let elapsed = ContinuousClock.now - began
    #expect(elapsed >= .seconds(2) && elapsed < .seconds(10))
    #expect(bench.modes == [.flush] && !bench.host.enabled && !bench.host.transitioning)
}

@Test @MainActor func restartAndCloudDeletionSkipTheFlush() async throws {
    let restarting = try QuietHostBench(); defer { restarting.close() }
    restarting.host.requestPublication()
    restarting.model.restartRequested = true
    await restarting.host.disable()
    #expect(restarting.modes.isEmpty && !restarting.host.enabled)

    let deleted = try QuietHostBench(); defer { deleted.close() }
    deleted.host.requestPublication()
    let generation = deleted.host.publishGeneration
    await deleted.host.turnOff(flushPending: false)
    #expect(deleted.modes.isEmpty && !deleted.host.enabled && deleted.host.publishGeneration > generation)
}

@Test @MainActor func wakingDuringTheSleepFlushAnnouncesNoSleep() async throws {
    let owner = UUID().uuidString, phone = UUID().uuidString.lowercased()
    var sockets: [ScriptedRemoteSocket] = []
    let channel = RemoteRealtime(role: "mac", device: UUID().uuidString.lowercased(), credentials: {
        RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: owner, token: "test")
    }, ready: {}, factory: { _ in let socket = ScriptedRemoteSocket(); sockets.append(socket); return socket }, monitorNetwork: false)
    let bench = try QuietHostBench(realtime: channel); defer { bench.close() }
    channel.start()
    func showPhone() async throws {
        try await bench.wait { channel.canSendPackets }
        let meta = ["role": "phone", "device": phone, "phx_ref": UUID().uuidString, "live": "1"]
        try sockets.last!.push(event: "presence_state", payload: ["phone:" + phone: ["metas": [meta]]], topic: "realtime:remote:" + owner.lowercased())
        try await bench.wait { channel.presence.livePhones == [phone] }
    }
    try await showPhone()
    try await bench.wait { bench.modes == [.active] && !bench.host.hasPendingPublication }

    bench.host.requestPublication()
    bench.holds = true
    bench.host.systemWillSleep()
    try await bench.wait { bench.modes.last == .flush }
    #expect(channel.state == .connected, "The channel stays until the flush ends")
    bench.host.systemDidWake()
    try await bench.wait { sockets.count == 2 }
    bench.holds = false
    try await showPhone()
    try await bench.settle()
    let notices = sockets.flatMap(\.sent).filter { (($0["payload"] as? [String: Any])?["payload"] as? [String: String])?["kind"] == "host_status" }
    #expect(notices.isEmpty && channel.state == .connected && bench.host.activity != nil)
    channel.stop()
}

@Test @MainActor func theSleepFlushPublishesTheSnapshotAndFullTextForReal() async throws {
    let bench = try QuietHostBench(recordsModes: false); defer { bench.close() }
    let project = Project(path: bench.folder.path)
    var chat = Chat(id: "c-flush", projectID: project.id, title: "Flush", model: "m")
    chat.updated = Date(); chat.webSince = chat.updated
    bench.model.state.projects = [project]
    bench.model.state.chats = [chat]
    bench.model.chatID = chat.id
    bench.model.items = [TranscriptItem(id: "u1", kind: "user", text: "Question"), TranscriptItem(id: "a1", kind: "assistant", text: "Last answer")]

    bench.host.requestPublication(immediate: true)
    #expect(bench.host.hasPendingPublication && bench.host.lastPublishedSnapshot == nil)
    bench.host.systemWillSleep()
    // Any other publication stops at the sleep check, so only the flush can pass every check on its way.
    await #expect(throws: CancellationError.self) { try await bench.host.publishCurrentNow() }
    try await bench.wait { bench.host.lastPublishedSnapshot != nil }
    #expect(bench.host.lastPublishedSnapshot?.chats.first?.messages.map(\.id) == ["u1", "a1"])
    #expect(bench.host.lastPublishedSnapshot?.chats.first?.webMessages == 2)
    let requests = bench.recorder.lock.withLock { bench.recorder.requests }
    #expect(requests.filter { $0.url.hasSuffix("patch_remote_snapshot") }.count == 1)
    #expect(requests.contains { $0.url.contains("web_chat") && $0.body.map { String(decoding: $0, as: UTF8.self).contains("Last answer") } == true })
}

@Test @MainActor func remoteHostKeepsConnectionFromConfigWithARetiredProjectSelection() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let setup = folder.appendingPathComponent("setup.json"), config = folder.appendingPathComponent("mobile-remote.json")
    let saved: [String: Any] = ["url": "https://example.supabase.co", "key": "sb_publishable_fixture", "device": "mac-1",
                                "projects": [UUID().uuidString], "quietIntervalMinutes": 10]
    try JSONSerialization.data(withJSONObject: saved).write(to: config)
    let host = MobileRemoteHost(setupFile: setup, configFile: config)
    #expect(host.url == "https://example.supabase.co" && host.key == "sb_publishable_fixture")
    host.quietIntervalMinutes = 30
    let rewritten = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    #expect(rewritten["device"] as? String == "mac-1")
    #expect(rewritten["projects"] == nil)
}

@Test @MainActor func remoteHostLeavesInstallerHandoffUntilSettingsAreOpened() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let setup = ["url": "https://example.supabase.co", "key": "sb_publishable_fixture", "email": "owner@example.invalid", "password": "fixture-only"]
    try JSONEncoder().encode(setup).write(to: file)
    let host = MobileRemoteHost(setupFile: file)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(host.password.isEmpty)
    host.prepareConnection()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(host.url == setup["url"])
    #expect(host.email == setup["email"])
    #expect(host.password == setup["password"])
    #expect(!host.enabled)
    host.prepareConnection()
    #expect(host.password == setup["password"])
}

@Test func remoteInstallerHandoffConsumesOnceAndRejectsPrivilegedKeys() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    var setup = ["url": "https://example.supabase.co", "key": "sb_secret_forbidden", "email": "owner@example.invalid", "password": "fixture-only"]
    try JSONEncoder().encode(setup).write(to: file)
    #expect(throws: RemoteFailure.self) { try RemoteSetup.consume(file) }
    #expect(FileManager.default.fileExists(atPath: file.path))
    setup["key"] = "sb_publishable_fixture"
    try JSONEncoder().encode(setup).write(to: file)
    #expect(try RemoteSetup.consume(file)?.email == setup["email"])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try RemoteSetup.consume(file) == nil)
}

@Test func remoteJournalSurvivesRestartAndFailsClosedOnCorruption() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("journal.json")
    let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString,
        project: UUID().uuidString, chat: "chat", kind: "send", text: "Привет / Hello")
    try await RemoteJournal(file: file).begin(command)
    await #expect(throws: RemoteFailure.self) { try await RemoteJournal(file: file).begin(command) }
    try Data("broken".utf8).write(to: file)
    let fresh = RemoteCommand(owner: command.owner, device: command.device, project: command.project,
        chat: "chat", kind: "send", text: "Second")
    await #expect(throws: (any Error).self) { try await RemoteJournal(file: file).begin(fresh) }
    #expect(try String(contentsOf: file, encoding: .utf8) == "broken")
}
@Test func remoteCommandsRejectUnknownKindsEmptyMessagesAndStaleShape() throws {
    func command(_ kind: String, text: String = "") -> RemoteCommand {
        RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString, chat: "chat", kind: kind, text: text)
    }
    #expect(throws: RemoteFailure.self) { try command("shell", text: "echo bad").validate() }
    #expect(throws: RemoteFailure.self) { try command("send", text: " \n").validate() }
    #expect(throws: RemoteFailure.self) { try command("allow").validate() }
    #expect(throws: RemoteFailure.self) { try command("send", text: String(repeating: "я", count: RemoteCommand.textBytes / 2 + 1)).validate() }
    try command("stop").validate()
    try command("send", text: "Русский / English").validate()
}
@Test func remoteConfigurationRejectsSecretsAndUnsafeEndpoints() {
    #expect(throws: RemoteFailure.self) { try RemoteAPI(url: "http://project.supabase.co", key: "sb_publishable_test") }
    #expect(throws: RemoteFailure.self) { try RemoteAPI(url: "https://user:password@project.supabase.co", key: "sb_publishable_test") }
    #expect(throws: RemoteFailure.self) { try RemoteAPI(url: "https://project.supabase.co", key: "sb_secret_private") }
    let payload = Data(#"{"role":"service_role"}"#.utf8).base64EncodedString()
    #expect(throws: RemoteFailure.self) { try RemoteAPI(url: "https://project.supabase.co", key: "ey.\(payload).signature") }
}
@Test @MainActor func remoteSnapshotOnlyIncludesSelectedProjectsAndSafePresentation() async throws {
    let model = WorkspaceModel()
    let selected = Project(path: "/tmp/selected")
    let excluded = Project(path: "/tmp/private")
    model.state.projects = [selected, excluded]
    model.state.chats = [Chat(id: "one", projectID: selected.id, title: "Included", model: ""),
                         Chat(id: "two", projectID: excluded.id, title: "Excluded", model: "")]
    model.chatID = "one"
    model.items = [TranscriptItem(id: "message", kind: "assistant", text: "Привет / Hello"),
                   TranscriptItem(id: "tool", kind: "tool", text: "private tool output")]
    let result = await model.remoteSnapshot(projects: [selected.id.uuidString])
    #expect(result.projects.map(\.name) == ["selected"])
    #expect(result.chats.map(\.id) == ["one"])
    #expect(result.chats.first?.messages.map(\.text) == ["Привет / Hello"])
    let serialized = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    #expect(!serialized.contains("/tmp")); #expect(!serialized.contains("private"))
    let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: excluded.id.uuidString, chat: "one", kind: "stop")
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
}

@Test(arguments: [false, true]) @MainActor func remoteSendPreservesDesktopDraftAndStopCannotTargetANewerTurn(visible: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json
    for line in sys.stdin:
        request = json.loads(line)
        if 'id' not in request: continue
        result = {'userAgent':'codex/0.160.0 fixture'}
        if request.get('method') == 'turn/start': result = {'turn': {'id':'remote-turn'}}
        print(json.dumps({'id':request['id'], 'result':result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: folder.appendingPathComponent("state.sqlite")), summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]
    model.state.chats = [Chat(id: "remote-chat", projectID: project.id, title: "Remote", model: "")]
    model.projectID = project.id; model.draft = "Desktop draft"; model.connected = true; model.authenticated = true
    model.chatID = visible ? "remote-chat" : nil
    let send = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: "remote-chat", kind: "send", text: "From phone")
    #expect(try await model.executeRemote(send) == "submitted")
    #expect(model.chatID == (visible ? "remote-chat" : nil)); #expect(model.draft == "Desktop draft")
    if visible {
        #expect(model.items.filter { $0.kind == "user" }.count == 1)
        TranscriptItem.merge(TranscriptItem(id: "native-user-1", kind: "user", text: "From phone"), into: &model.items)
        #expect(model.items.filter { $0.kind == "user" }.map(\.id) == ["native-user-1"])
        TranscriptItem.merge(TranscriptItem(id: "native-user-1", kind: "user", text: "From phone"), into: &model.items)
        #expect(model.items.filter { $0.kind == "user" }.count == 1)
        TranscriptItem.merge(TranscriptItem(id: "native-user-2", kind: "user", text: "From phone"), into: &model.items)
        #expect(model.items.filter { $0.kind == "user" }.count == 2)
    }
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(send) }
    let stop = RemoteCommand(owner: send.owner, device: send.device, project: send.project, chat: send.chat, kind: "stop", turn: "older-turn")
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(stop) }
    let correct = RemoteCommand(owner: send.owner, device: send.device, project: send.project, chat: send.chat, kind: "stop", turn: "remote-turn")
    #expect(try await model.executeRemote(correct) == "stop_requested")
    await connection.stop()
}

@Test func phoneMessagesRecordTruncationAndOlderSnapshotsStillDecode() throws {
    let long = String(repeating: "a", count: RemoteMessage.textLimit + 5)
    let clipped = RemoteMessage(id: "m", role: "assistant", fullText: long)
    #expect(clipped.text.count == RemoteMessage.textLimit)
    #expect(clipped.truncated == true)
    #expect(RemoteMessage(id: "s", role: "assistant", fullText: "short").truncated == nil)

    var streamed = RemoteMessage(id: "d", role: "assistant", text: String(repeating: "b", count: RemoteMessage.textLimit - 2))
    streamed.append("cc")
    #expect(streamed.truncated == nil)
    streamed.append("d")
    #expect(streamed.text.count == RemoteMessage.textLimit && streamed.truncated == true)
    streamed.append("e")
    #expect(streamed.text.hasSuffix("cc"))

    // Hosts and phones built before these fields keep working in both directions.
    let old = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"c","project":"p","title":"t","running":true,"messages":[{"id":"m","role":"user","text":"hi"}],"approvals":[]}"#.utf8))
    #expect(old.activity == nil && old.runningSince == nil && old.messages[0].truncated == nil)
    #expect(old.elapsed() == nil)
}

@Test func runningChatShowsElapsedTimeOnlyWhileRunning() {
    var chat = RemoteChat(id: "c", project: "p", title: "t", running: true, messages: [], approvals: [])
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    chat.runningSince = ISO8601DateFormatter().string(from: start)
    let english = L10n.language == .english
    #expect(chat.elapsed(now: start.addingTimeInterval(42)) == (english ? "42s" : "42 с"))
    #expect(chat.elapsed(now: start.addingTimeInterval(125)) == (english ? "2m 5s" : "2 мин 5 с"))
    #expect(chat.elapsed(now: start.addingTimeInterval(-10)) == (english ? "0s" : "0 с"))
    chat.running = false
    #expect(chat.elapsed(now: start.addingTimeInterval(42)) == nil)
}

@Test @MainActor func phoneSnapshotPublishesRunningActivityAndStartUntilTheTurnEnds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    let chat = Chat(session: .init(connection: .appClaude, nativeID: "native"), projectID: project.id, title: "Work", model: "claude")
    model.state.projects = [project]; model.state.chats = [chat]
    var published = await model.remoteSnapshot(projects: [project.id.uuidString]).chats[0]
    #expect(!published.running && published.activity == nil && published.runningSince == nil)
    // The phone names the agent and settings of a Claude chat too (read-only while disconnected).
    #expect(published.agent == RemoteModelOption.claudeAgent && published.settings?.options.model == "claude" && published.settings?.canEdit == false)

    await model.receive(.init(session: chat.nativeSession, payload: .started(turn: "turn")))
    await model.receive(.init(session: chat.nativeSession, payload: .status(turn: "turn", text: "Reading " + String(repeating: "x", count: 300))))
    published = await model.remoteSnapshot(projects: [project.id.uuidString]).chats[0]
    #expect(published.running)
    #expect(published.activity?.hasPrefix("Reading ") == true && published.activity?.count == RemoteChat.activityLimit)
    let start = try #require(published.runningSince.flatMap { ISO8601DateFormatter().date(from: $0) })
    #expect(abs(start.timeIntervalSinceNow) < 60)
}

@Test func onlyTheEndOfAnAgentReplyGetsCopyAndShare() {
    let messages = [
        RemoteMessage(id: "u1", role: "user", fullText: "сделай"),
        RemoteMessage(id: "a1", role: "assistant", fullText: "Смотрю код."),
        RemoteMessage(id: "a2", role: "assistant", fullText: "Готово."),
        RemoteMessage(id: "u2", role: "user", fullText: "ещё"),
        RemoteMessage(id: "a3", role: "assistant", fullText: "Пишу тесты."),
    ]
    var chat = RemoteChat(id: "c", project: "p", title: "t", running: true, messages: messages, approvals: [])
    // While the turn runs, its latest note is not an answer yet.
    #expect(chat.answerEnds == ["a2"])
    chat.running = false
    #expect(chat.answerEnds == ["a2", "a3"])
}

@Test @MainActor func remoteHostStaysAwakeOnlyWhileAccessIsOnAndChecksTheChannelWhenTheDisplayWakes() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let host = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"), configFile: folder.appendingPathComponent("remote.json"))
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let api = try RemoteAPI(url: "https://example.invalid", key: "sb_publishable_fixture",
                            storage: RemoteSessionStorage(read: { _ in nil }, write: { _, _ in }))
    var sockets: [ScriptedRemoteSocket] = []
    let channel = RemoteRealtime(role: "mac", device: UUID().uuidString.lowercased(), credentials: {
        RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: UUID().uuidString, token: "test")
    }, ready: {}, factory: { _ in let socket = ScriptedRemoteSocket(); sockets.append(socket); return socket },
       heartbeatInterval: .seconds(600), monitorNetwork: false)
    func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate())
    }
    host.systemDidWake()
    #expect(host.activity == nil)
    host.attachForTesting(model: model, api: api, realtime: channel)
    host.systemDidWake()
    #expect(host.activity != nil)
    try await wait { channel.state == .connected }
    try await wait { host.displayDidWake(); return sockets[0].sent.contains { $0["event"] as? String == "heartbeat" } }

    host.systemWillSleep()
    #expect(host.activity == nil && channel.state == .stopped)
    host.displayDidWake()
    #expect(channel.state == .stopped)
    host.systemDidWake()
    #expect(host.activity != nil)
    try await wait { sockets.count == 2 && channel.state == .connected }
    await host.disable()
    #expect(host.activity == nil && channel.state == .stopped)

    var failSetup = true
    let failingChannel = RemoteRealtime(role: "mac", device: UUID().uuidString.lowercased(), credentials: {
        RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: UUID().uuidString, token: "test")
    }, ready: { if failSetup { throw RemoteFailure.realtimeSetup } },
       factory: { _ in ScriptedRemoteSocket() }, monitorNetwork: false)
    host.attachForTesting(model: model, api: api, realtime: failingChannel)
    failingChannel.start()
    try await wait { failingChannel.state == .failed }
    failSetup = false
    host.displayDidWake()
    try await wait { failingChannel.state == .connected }
    await host.disable()
}

@Test @MainActor func remoteHostAllowsNewChatVoiceOnlyForEnabledPublishedProjects() {
    let enabled = UUID()
    let disabled = UUID()
    let published = [
        RemoteProject(id: enabled.uuidString, name: "Enabled"),
        RemoteProject(id: disabled.uuidString, name: "Disabled"),
    ]
    #expect(MobileRemoteHost.allowsNewChatVoice("create:" + enabled.uuidString.lowercased(), enabledProjects: [enabled.uuidString], publishedProjects: published))
    #expect(MobileRemoteHost.allowsNewChatVoice("create:" + enabled.uuidString.uppercased(), enabledProjects: [enabled.uuidString], publishedProjects: published))
    #expect(!MobileRemoteHost.allowsNewChatVoice("create:" + disabled.uuidString.lowercased(), enabledProjects: [enabled.uuidString], publishedProjects: published))
    #expect(!MobileRemoteHost.allowsNewChatVoice("create:" + UUID().uuidString.lowercased(), enabledProjects: [enabled.uuidString], publishedProjects: published))
    #expect(!MobileRemoteHost.allowsNewChatVoice("create:", enabledProjects: [enabled.uuidString], publishedProjects: published))
    #expect(!MobileRemoteHost.allowsNewChatVoice(enabled.uuidString, enabledProjects: [enabled.uuidString], publishedProjects: published))
}

@Test @MainActor func remoteSnapshotPublishesHandoffProposalsAndHandlesDismissAndInvalidLaunch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("handoffs", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    model.handoffProposalDirectory = inbox
    let project = Project(path: root.appendingPathComponent("Alpha").path)
    let targetProject = Project(path: root.appendingPathComponent("Beta").path)
    let chat = Chat(session: .init(connection: .appClaude, nativeID: "native"), projectID: project.id, title: "Parent", model: "claude")
    model.state.projects = [project, targetProject]
    model.state.chats = [chat]

    let proposal = HandoffProposal(id: "handoff-remote-1", sourceChatID: chat.id, targetProjectID: targetProject.id,
                                   targetProjectName: targetProject.name, title: "Build Web card",
                                   prompt: "Add handoff card to Switchboard Web", useWorktree: true)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let file = inbox.appendingPathComponent(proposal.id + ".json")
    try encoder.encode(proposal).write(to: file)

    let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    let published = try #require(snapshot.chats.first { $0.id == chat.id })
    let remoteHandoff = try #require(published.handoffs?.first)
    #expect(remoteHandoff.id == proposal.id)
    #expect(remoteHandoff.targetProjectID == targetProject.id.uuidString)
    #expect(remoteHandoff.targetProjectName == targetProject.name)
    #expect(remoteHandoff.title == proposal.title)
    #expect(remoteHandoff.prompt == proposal.prompt)
    #expect(remoteHandoff.useWorktree == true)

    let owner = UUID().uuidString, device = UUID().uuidString
    // Unknown role or unregistered target project fails closed without consuming the staged proposal file.
    let badRole = try RemoteCommand.launchHandoff(owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
                                                  payload: RemoteHandoffLaunch(id: proposal.id, project: targetProject.id.uuidString,
                                                                               agent: RemoteModelOption.claudeAgent, role: "unknown-role",
                                                                               title: proposal.title, prompt: proposal.prompt))
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(badRole) }
    #expect(FileManager.default.fileExists(atPath: file.path))

    let badTarget = try RemoteCommand.launchHandoff(owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
                                                    payload: RemoteHandoffLaunch(id: proposal.id, project: UUID().uuidString,
                                                                                 agent: RemoteModelOption.claudeAgent,
                                                                                 title: proposal.title, prompt: proposal.prompt))
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(badTarget) }
    #expect(FileManager.default.fileExists(atPath: file.path))

    // Hide collapses the card and syncs hidden state without consuming the proposal file.
    let hide = try RemoteCommand.setHandoffHidden(owner: owner, device: device, project: project.id.uuidString, chat: chat.id, proposalID: proposal.id, hidden: true)
    #expect(try await model.executeRemote(hide) == "submitted")
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(model.isHandoffProposalHidden(proposal.id))
    let hiddenSnap = await model.remoteSnapshot(projects: [project.id.uuidString])
    #expect(hiddenSnap.chats.first { $0.id == chat.id }?.handoffs?.first?.hidden == true)

    let show = try RemoteCommand.setHandoffHidden(owner: owner, device: device, project: project.id.uuidString, chat: chat.id, proposalID: proposal.id, hidden: false)
    #expect(try await model.executeRemote(show) == "submitted")
    #expect(!model.isHandoffProposalHidden(proposal.id))
    let shownSnap = await model.remoteSnapshot(projects: [project.id.uuidString])
    #expect(shownSnap.chats.first { $0.id == chat.id }?.handoffs?.first?.hidden == nil)

    // Hide again before dismissing so we verify dismiss prunes hiddenHandoffProposalIDs.
    model.setHandoffProposalHidden(proposal.id, hidden: true)
    #expect(model.isHandoffProposalHidden(proposal.id))

    // Dismiss removes the staged file, clears the snapshot, and prunes hidden state.
    let dismiss = RemoteCommand.dismissHandoff(owner: owner, device: device, project: project.id.uuidString, chat: chat.id, proposalID: proposal.id)
    let result = try await model.executeRemote(dismiss)
    #expect(result == "submitted")
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(!model.isHandoffProposalHidden(proposal.id))
    #expect(model.state.hiddenHandoffProposalIDs == nil)
    let after = await model.remoteSnapshot(projects: [project.id.uuidString])
    #expect(after.chats.first { $0.id == chat.id }?.handoffs == nil)

    // Repeating dismiss or hide after consumption is rejected.
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(dismiss) }
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(hide) }
}

@MainActor
@Test func remoteHandoffPlanSnapshotAndQueueCommandsEnforceDigestsAndOperatorGuard() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-handoff-plan-\(UUID().uuidString)", isDirectory: true)
    let plansDir = dir.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = dir.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    var project = Project(path: dir.appendingPathComponent("Main").path)
    project.chatRoleID = AgentRoleID.developer
    let chat = Chat(id: "creator-chat", projectID: project.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do step 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do step 2", acceptanceCriteria: "All green", status: .pending)
    let plan = HandoffPlan(sourceChatID: chat.id, title: "Remote Plan", documentPath: "docs/spec.md", steps: [step1, step2])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    let prop1 = HandoffProposal(
        id: det1, sourceChatID: chat.id, targetProjectID: project.id, targetProjectName: project.name,
        title: step1.title, prompt: step1.prompt, useWorktree: false,
        planID: plan.id, stepID: step1.id, stepPosition: 1, totalSteps: 2
    )
    try HandoffProposalInbox.write(prop1, directory: inboxDir)

    let model = WorkspaceModel(
        store: AppStore(file: dir.appendingPathComponent("meta.sqlite")),
        summaryResources: nil
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [project]
    model.state.chats = [chat]
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    // 1. Snapshot includes optional handoffPlan and plan metadata on RemoteHandoffProposal.
    let snap = await model.remoteSnapshot(projects: [project.id.uuidString])
    let publishedChat = try #require(snap.chats.first { $0.id == chat.id })
    let remotePlan = try #require(publishedChat.handoffPlan)
    #expect(remotePlan.id == plan.id)
    #expect(remotePlan.documentPath == "docs/spec.md")
    #expect(remotePlan.steps.count == 2)
    #expect(remotePlan.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: plan))
    let remoteProp = try #require(publishedChat.handoffs?.first)
    #expect(remoteProp.planID == plan.id)
    #expect(remoteProp.stepID == step1.id)
    #expect(remoteProp.stepPosition == 1)
    #expect(remoteProp.totalSteps == 2)

    // 2. Stale/mismatched digest on handoff-plan-auto: enable fails closed.
    let owner = UUID().uuidString, device = UUID().uuidString
    let staleEnable = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "enable", planDigest: String(repeating: "0", count: 64), agent: RemoteModelOption.claudeAgent, openChat: false)
    )
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(staleEnable) }
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled == false)

    // 3. Valid digest enables autoAdvance; pause and resume work; Operator role blocks enable.
    let validEnable = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "enable", planDigest: remotePlan.planImmutableDigest, agent: RemoteModelOption.claudeAgent, openChat: true)
    )
    #expect(try await model.executeRemote(validEnable) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled == true)
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceOpenChat == true)

    let pauseCmd = RemoteCommand.handoffPlanPause(owner: owner, device: device, project: project.id.uuidString, chat: chat.id, planID: plan.id)
    #expect(try await model.executeRemote(pauseCmd) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .userPaused)

    let resumeCmd = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "resume", planDigest: remotePlan.planImmutableDigest)
    )
    #expect(try await model.executeRemote(resumeCmd) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // 4. Operator role on project blocks remote enable.
    model.disableHandoffPlanAutoAdvance(planID: plan.id)
    model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(validEnable) }
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled == false)
    model.state.projects[0].chatRoleID = AgentRoleID.developer

    // 5. Stage-next command stages step 2 card; cancel command cancels the plan.
    let stageNextCmd = try RemoteCommand.handoffPlanStageNext(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanStageNext(planID: plan.id, stepID: step1.id, summary: "Done from web")
    )
    #expect(try await model.executeRemote(stageNextCmd) == "submitted")
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    #expect(model.handoffProposals.contains { $0.id == det2 })

    let cancelCmd = RemoteCommand.handoffPlanCancel(owner: owner, device: device, project: project.id.uuidString, chat: chat.id, planID: plan.id)
    #expect(try await model.executeRemote(cancelCmd) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).cancelledAt != nil)
    #expect(!model.handoffProposals.contains { $0.id == det2 })
}

@MainActor
@Test func remoteHandoffPlanModelEffortValidationLegacyReapproveAndSnapshotPublication() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-handoff-model-\(UUID().uuidString)", isDirectory: true)
    let plansDir = dir.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = dir.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    var project = Project(path: dir.appendingPathComponent("Main").path)
    project.chatRoleID = AgentRoleID.developer
    let chat = Chat(id: "creator-chat", projectID: project.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", status: .pending)
    let plan = HandoffPlan(sourceChatID: chat.id, title: "Model Plan", steps: [step1, step2])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    try HandoffProposalInbox.write(
        HandoffProposal(id: det1, sourceChatID: chat.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step1.title, prompt: step1.prompt, useWorktree: false,
                        planID: plan.id, stepID: step1.id, stepPosition: 1, totalSteps: 2),
        directory: inboxDir
    )

    let model = WorkspaceModel(
        store: AppStore(file: dir.appendingPathComponent("meta.sqlite")),
        summaryResources: nil
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [project]
    model.state.chats = [chat]
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    let claudeCatalog = try #require(model.modelCatalog(.appClaude))
    let chosenModel = try #require(claudeCatalog.runnable.first?.id)
    let chosenEffort = "high"
    let digest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
    let owner = UUID().uuidString, device = UUID().uuidString

    // 1. Validation rejects contradictory useDefaultModel + model/effort, control chars, and fields on resume/disable.
    #expect(throws: RemoteFailure.self) {
        try RemoteHandoffPlanAuto(planID: plan.id, action: "enable", planDigest: digest, agent: RemoteModelOption.claudeAgent, model: chosenModel, useDefaultModel: true).validate()
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteHandoffPlanAuto(planID: plan.id, action: "enable", planDigest: digest, agent: RemoteModelOption.claudeAgent, model: "bad\nmodel").validate()
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteHandoffPlanAuto(planID: plan.id, action: "resume", planDigest: digest, model: chosenModel).validate()
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteHandoffPlanAuto(planID: plan.id, action: "disable", useDefaultModel: true).validate()
    }
    #expect(throws: RemoteFailure.self) {
        try RemoteHandoffLaunch(id: det1, project: project.id.uuidString, agent: RemoteModelOption.claudeAgent, model: chosenModel, useDefaultModel: true, title: "T", prompt: "P").validate()
    }

    // 2. Enable with explicit model + effort persists into approvedSteps and publishes in RemoteHandoffPlan & RemoteHandoffProposal.
    let enableExplicit = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "enable", planDigest: digest, agent: RemoteModelOption.claudeAgent, model: chosenModel, effort: chosenEffort, openChat: false)
    )
    #expect(try await model.executeRemote(enableExplicit) == "submitted")
    let approved1 = try #require(model.handoffPlanControl(for: plan.id).approvedSteps[step1.id])
    #expect(approved1.model == chosenModel)
    #expect(approved1.effort == chosenEffort)

    let snap = await model.remoteSnapshot(projects: [project.id.uuidString])
    let publishedChat = try #require(snap.chats.first { $0.id == chat.id })
    #expect(publishedChat.handoffPlan?.autoAdvanceModel == chosenModel)
    #expect(publishedChat.handoffPlan?.autoAdvanceEffort == chosenEffort)
    #expect(publishedChat.handoffs?.first?.defaultModel == chosenModel)
    #expect(publishedChat.handoffs?.first?.defaultEffort == chosenEffort)

    // 3. Invalid remote model or hidden "max" effort fails closed without raising a macOS UI error alert.
    model.error = nil
    let badModelCmd = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "reapprove", planDigest: digest, agent: RemoteModelOption.claudeAgent, model: "nonexistent-model-xyz", effort: chosenEffort)
    )
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(badModelCmd) }
    #expect(model.error == nil)

    let badEffortCmd = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "reapprove", planDigest: digest, agent: RemoteModelOption.claudeAgent, model: chosenModel, effort: "max")
    )
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(badEffortCmd) }
    #expect(model.error == nil)

    // 4. Legacy reapprove omitting model/effort/useDefaultModel fails closed when explicit selection is active.
    model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .planModified)
    let legacyReapprove = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "reapprove", planDigest: digest, agent: RemoteModelOption.claudeAgent, openChat: false)
    )
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(legacyReapprove) }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)
    #expect(model.handoffPlanControl(for: plan.id).approvedSteps[step1.id]?.model == chosenModel)

    // 5. Explicit useDefaultModel: true on reapprove resets cleanly to project default (nil/nil).
    let explicitDefaultReapprove = try RemoteCommand.handoffPlanAuto(
        owner: owner, device: device, project: project.id.uuidString, chat: chat.id,
        payload: RemoteHandoffPlanAuto(planID: plan.id, action: "reapprove", planDigest: digest, agent: RemoteModelOption.claudeAgent, useDefaultModel: true, openChat: false)
    )
    #expect(try await model.executeRemote(explicitDefaultReapprove) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)
    #expect(model.handoffPlanControl(for: plan.id).approvedSteps[step1.id]?.model == nil)
    #expect(model.handoffPlanControl(for: plan.id).approvedSteps[step1.id]?.effort == nil)

    // 6. Legacy reapprove succeeds when existing plan already uses project default (nil/nil).
    model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .planModified)
    #expect(try await model.executeRemote(legacyReapprove) == "submitted")
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)
}

@Test @MainActor func remoteSnapshotPublishesAllActiveMacAndWebChatsWithBoundedPayloadAndParityMetadata() async throws {
    let model = WorkspaceModel()
    let visible = Project(path: "/tmp/visible-project")
    var hidden = Project(path: "/tmp/hidden-project")
    hidden.hidden = true
    var removed = Project(path: "/tmp/removed-project")
    removed.hidden = true; removed.removed = true
    model.state.projects = [hidden, visible, removed]

    let now = Date()
    var chats: [Chat] = (0..<64).map { index in
        var chat = Chat(id: "mac-\(String(format: "%02d", index))", projectID: visible.id, title: "Mac \(index)", model: "")
        chat.updated = now.addingTimeInterval(-Double(index * 60))
        if index == 25 { chat.sidebarOrder = 1; chat.unreadCompletionID = "done-25" }
        return chat
    }
    var pinnedOld = Chat(id: "mac-pinned-old", projectID: visible.id, title: "Pinned old", model: "")
    pinnedOld.updated = now.addingTimeInterval(-30 * 24 * 3600)
    pinnedOld.pinned = true
    var webChat = Chat(id: "web:recent", projectID: visible.id, title: "Web chat", model: "")
    webChat.updated = now.addingTimeInterval(-30 * 60)
    webChat.webSince = webChat.updated
    var archived = Chat(id: "mac-archived", projectID: visible.id, title: "Archived", model: "")
    archived.archived = true
    archived.updated = now
    var hiddenProjectChat = Chat(id: "hidden-chat", projectID: hidden.id, title: "Hidden project", model: "")
    hiddenProjectChat.updated = now
    chats += [pinnedOld, webChat, archived, hiddenProjectChat]
    model.state.chats = chats

    // Open chat beyond the top 20 verifies payload message bounding (4 messages vs 20 for top 20).
    model.chatID = "mac-25"
    model.items = (0..<12).map { TranscriptItem(id: "m\($0)", kind: $0 % 2 == 0 ? "user" : "assistant", text: "Message \($0)") }

    let snapshot = await model.remoteSnapshot(projects: model.state.remoteProjectIDs)
    // Hidden projects follow the shown ones and are marked; deleted projects and archived chats are excluded.
    // Total chats stay within the 60-chat RPC cap.
    #expect(snapshot.projects.map(\.id) == [visible.id.uuidString, hidden.id.uuidString])
    #expect(snapshot.projects.map(\.hidden) == [nil, true])
    #expect(snapshot.chats.count == RemoteSnapshot.chatLimit)
    #expect(!snapshot.chats.contains { $0.id == "mac-archived" })
    #expect(snapshot.chats.contains { $0.id == "hidden-chat" })
    // Pinned older chat is prioritized and kept even when > 60 active chats exist.
    #expect(snapshot.chats.contains { $0.id == "mac-pinned-old" && $0.pinned == true })
    // Both macOS chats beyond top 20 and web chats are present, with bounded snapshot message previews.
    let mac25 = try #require(snapshot.chats.first { $0.id == "mac-25" })
    #expect(mac25.web == nil)
    #expect(mac25.messages.count == WebChats.snapshotMessages)
    #expect(mac25.sidebarOrder == 1)
    #expect(mac25.unread == true)
    #expect(mac25.unreadCompletionID == "done-25")
    #expect(mac25.updated != nil)
    let webListed = try #require(snapshot.chats.first { $0.id == "web:recent" })
    #expect(webListed.web == true)
    #expect(webListed.updated != nil)
}

@Test @MainActor func remoteChatReadCommandValidatesAndClearsMatchingUnreadCompletionWithoutTouchingNewerTurns() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(store: store)
    let project = Project(path: folder.path)
    let otherProject = Project(path: folder.appendingPathComponent("other").path)
    model.state.projects = [project, otherProject]

    let chatID = "0B99A744-C627-4311-9FC1-9ACEB10089F0"
    var archived = Chat(id: "archived-chat", projectID: project.id, title: "Archived", model: "")
    archived.archived = true
    archived.unreadCompletionID = "turn:archived-chat:1"
    model.state.chats = [
        Chat(id: chatID, projectID: project.id, title: "Step 1", model: ""),
        Chat(id: "other-chat", projectID: project.id, title: "Other", model: ""),
        archived,
    ]
    model.chatID = "other-chat"
    let completion1 = "turn:\(chatID):turn-1"
    model.recordUnreadCompletion(threadID: chatID, completionID: completion1)
    model.notices = [
        AppNotice(threadID: chatID, title: "Ответ готов", detail: "", completionID: completion1),
        AppNotice(threadID: chatID, title: "Требуется действие", detail: "", actionID: "act-1"),
        AppNotice(threadID: "other-chat", title: "Ответ готов", detail: "", completionID: "turn:other-chat:1"),
    ]

    let owner = UUID().uuidString.lowercased()
    let device = UUID().uuidString.lowercased()

    // Validation checks on RemoteCommand.markRead.
    let validCmd = RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: chatID, completionID: completion1)
    try validCmd.validate()
    #expect(RemoteCommand.isQueueControlText(validCmd.text))
    #expect(try validCmd.chatReadCompletionID() == completion1)

    let isInvalidCommand: (any Error) -> Bool = { error in
        if case RemoteFailure.invalidCommand = error { return true }
        return false
    }
    for bad in [
        RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: chatID, completionID: "   "),
        RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: chatID, completionID: "turn:\(chatID)\nbad"),
        RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: chatID, completionID: String(repeating: "a", count: RemoteCommand.unreadCompletionIDBytes + 1)),
    ] {
        #expect { try bad.validate() } throws: { isInvalidCommand($0) }
    }
    var withTurn = validCmd
    withTurn.turn = "turn-1"
    #expect { try withTurn.validate() } throws: { isInvalidCommand($0) }

    // Boundary checks: wrong project, archived chat, and unknown chat fail closed.
    let wrongProjectCmd = RemoteCommand.markRead(owner: owner, device: device, project: otherProject.id.uuidString, chat: chatID, completionID: completion1)
    await #expect { _ = try await model.executeRemote(wrongProjectCmd) } throws: { isInvalidCommand($0) }
    let archivedCmd = RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: archived.id, completionID: "turn:archived-chat:1")
    await #expect { _ = try await model.executeRemote(archivedCmd) } throws: { isInvalidCommand($0) }
    let unknownCmd = RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: "missing", completionID: completion1)
    await #expect { _ = try await model.executeRemote(unknownCmd) } throws: { isInvalidCommand($0) }

    // Stale completion ID must not clear the current unread completion or its notice.
    let staleCmd = RemoteCommand.markRead(owner: owner, device: device, project: project.id.uuidString, chat: chatID, completionID: "turn:\(chatID):older")
    #expect(try await model.executeRemote(staleCmd) == "submitted")
    #expect(model.state.chats[0].unreadCompletionID == completion1)
    #expect(model.notices.contains { $0.threadID == chatID && $0.completionID == completion1 })

    // Matching completion ID clears unread state, unread notice (preserving action/other notices), persists, and updates snapshot.
    #expect(try await model.executeRemote(validCmd) == "submitted")
    #expect(model.state.chats[0].unreadCompletionID == nil)
    #expect(!model.state.chats[0].hasUnreadResponse)
    #expect(model.unreadResponseItems[chatID] == nil)
    #expect(!model.notices.contains { $0.threadID == chatID && $0.completionID != nil })
    #expect(model.notices.contains { $0.threadID == chatID && $0.actionID == "act-1" })
    #expect(model.notices.contains { $0.threadID == "other-chat" })
    #expect(try await store.load().chats.first(where: { $0.id == chatID })?.unreadCompletionID == nil)

    let clearedSnapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    let publishedCleared = try #require(clearedSnapshot.chats.first { $0.id == chatID })
    #expect(publishedCleared.unread == nil)
    #expect(publishedCleared.unreadCompletionID == nil)

    // Repeat acknowledgement on an already-read chat is a safe idempotent no-op.
    #expect(try await model.executeRemote(validCmd) == "submitted")

    // A newer completed turn becomes unread again and publishes its new completion ID.
    let completion2 = "turn:\(chatID):turn-2"
    model.recordUnreadCompletion(threadID: chatID, completionID: completion2)
    let newerSnapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    let publishedNewer = try #require(newerSnapshot.chats.first { $0.id == chatID })
    #expect(publishedNewer.unread == true)
    #expect(publishedNewer.unreadCompletionID == completion2)
    // Stale ack for turn-1 must not clear turn-2.
    #expect(try await model.executeRemote(validCmd) == "submitted")
    #expect(model.state.chats[0].unreadCompletionID == completion2)
}

private actor CompactionStubAgent: AgentIntegration {
    let connection: AgentConnectionID
    let capabilities: Set<AgentCapability>
    let modelsList: [AgentModelInfo]
    let permissions: AgentPermissionSupport
    nonisolated let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private(set) var compactCalls: [AgentSessionReference] = []
    private(set) var submittedPrompts: [String] = []
    private(set) var archiveCalls: [Bool] = []
    private(set) var deleteCalls: [AgentSessionReference] = []
    private(set) var answers: [AgentInteractionResponse] = []
    /// The answer to archiving and deleting is lost.
    private var losesAnswers = false
    func loseAnswers(_ lost: Bool) { losesAnswers = lost }
    private var changeResult: AgentResult<Void> { losesAnswers ? .failed(.init(delivery: .uncertain, diagnostic: "Lost")) : .success(()) }

    init(connection: AgentConnectionID, capabilities: Set<AgentCapability>, models: [AgentModelInfo] = [],
         permissions: AgentPermissionSupport = AgentPermissionSupport(roleProfiles: true)) {
        self.connection = connection
        self.capabilities = capabilities
        self.modelsList = models
        self.permissions = permissions
        var streamCont: AsyncStream<AgentEvent>.Continuation!
        self.events = AsyncStream { streamCont = $0 }
        self.continuation = streamCont
    }

    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(
            context: .init(connection: connection, accountRevision: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            identityMode: .appOwnedHome,
            capabilities: capabilities,
            permissions: permissions,
            routes: [.direct]
        )
    }

    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .success(.complete) }
    func models() async -> AgentResult<[AgentModelInfo]> { .success(modelsList) }
    func limits() async -> AgentResult<AccountLimits> { .rejected(.unsupported(.accountLimits)) }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        .success(request.session ?? AgentSessionReference(connection: connection, nativeID: "native-" + UUID().uuidString))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        submittedPrompts.append(request.prompt)
        let session = request.session ?? AgentSessionReference(connection: connection, nativeID: "native")
        return .success(AgentExecutionHandle(context: request.model.context, requestID: request.id, session: session, turnID: "turn-1"))
    }
    private(set) var cancelledTurns: [String?] = []
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> {
        cancelledTurns.append(execution.turnID)
        return losesAnswers ? .unavailable : .success(.confirmed)
    }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { answers.append(response); return .success(()) }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .rejected(.unsupported(.history)) }
    func compact(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        guard capabilities.contains(.contextCompaction) else { return .rejected(.unsupported(.contextCompaction)) }
        compactCalls.append(session)
        return changeResult
    }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        archiveCalls.append(archived)
        return changeResult
    }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        deleteCalls.append(session)
        return changeResult
    }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment, willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> {
        .rejected(.unsupported(.isolatedGeneration))
    }
    func cancelGeneration(_ id: UUID) async {}
    private(set) var stoppedTasks: [String?] = []
    func stopTasks(_ task: String?, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        stoppedTasks.append(task)
        return changeResult
    }
}

@Test @MainActor func remoteSessionDefaultEffortPrefersProfileMediumOverRawHigh() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-effort-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var agyProfile = AgentIntegrationFactory.antigravityProfile
    agyProfile.installation = nil
    let agy = agyProfile.connection
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini Neon", isDefault: false,
                              defaultEffort: "high", efforts: ["low", "medium", "high", "xhigh"])
    let stub = CompactionStubAgent(connection: agy, capabilities: [.interactiveSessions, .modelDiscovery], models: [neon])
    let registration = AgentRegistration(profile: agyProfile, integration: stub,
                                         home: folder.appendingPathComponent("agy"),
                                         generationHome: folder.appendingPathComponent("agy"), generationExecutable: nil)
    let model = WorkspaceModel(agents: [registration],
                          store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                          capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: folder.appendingPathComponent("codex"),
                          jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    model.state.projects = [project]
    model.projectID = project.id
    await model.connect(agy)

    let options = model.remoteNewChatModels(agy)
    #expect(options.first(where: { $0.id == "gemini-4-neon" })?.defaultEffort == "medium")

    var cmd = RemoteCommand(
        owner: UUID().uuidString.lowercased(),
        device: UUID().uuidString.lowercased(),
        project: project.id.uuidString,
        chat: "",
        kind: "create",
        text: "hello"
    )
    let chatID = "mobile:" + cmd.id.lowercased()
    cmd.chat = chatID
    cmd.settings = RemoteSettingsChange(options: RemoteChatOptions(model: "gemini-4-neon", effort: nil))
    #expect(try await model.executeRemote(cmd) == "submitted")
    let created = try #require(model.state.chats.first { $0.id == chatID })
    #expect(created.effort == "medium")
    await model.shutdown()
}

@Test @MainActor func compactCurrentChatUsesRPCWhenSupportedAndSlashCommandOtherwise() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compact-chat-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    var slashProfile = AgentIntegrationFactory.antigravityProfile
    slashProfile.installation = nil
    let rpcConn = AgentConnectionID.originalCodex
    let slashConn = slashProfile.connection
    let rpcStub = CompactionStubAgent(connection: rpcConn, capabilities: [.interactiveSessions, .contextCompaction])
    let slashStub = CompactionStubAgent(connection: slashConn, capabilities: [.interactiveSessions])
    let registrations = [
        AgentRegistration(profile: AgentIntegrationFactory.codexProfile, integration: rpcStub,
                          home: folder.appendingPathComponent("codex"),
                          generationHome: folder.appendingPathComponent("codex"), generationExecutable: nil),
        AgentRegistration(profile: slashProfile, integration: slashStub,
                          home: folder.appendingPathComponent("agy"),
                          generationHome: folder.appendingPathComponent("agy"), generationExecutable: nil),
    ]
    let model = WorkspaceModel(agents: registrations,
                          store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                          capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: folder.appendingPathComponent("codex"),
                          jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    model.state.projects = [project]
    model.projectID = project.id
    await model.connect(rpcConn)
    await model.connect(slashConn)

    // 1. Codex (supports .contextCompaction RPC): both compactCurrentChat() and typing "/compact" call compact RPC.
    let rpcSession = AgentSessionReference(connection: rpcConn, nativeID: "codex-native-1")
    let rpcChat = Chat(session: rpcSession, projectID: project.id, title: "Codex", model: "gpt-6.2-sol")
    model.state.chats = [rpcChat]
    model.chatID = rpcChat.id
    #expect(model.canCompactCurrentChat)
    await model.compactCurrentChat()
    #expect(await rpcStub.compactCalls == [rpcSession])
    #expect(await rpcStub.submittedPrompts.isEmpty)

    model.composer.text = "/compact"
    await model.send()
    #expect(await rpcStub.compactCalls == [rpcSession, rpcSession])
    #expect(await rpcStub.submittedPrompts.isEmpty)

    // 2. Antigravity (no .contextCompaction RPC): compactCurrentChat() sends "/compact" via submit.
    let slashSession = AgentSessionReference(connection: slashConn, nativeID: "agy-native-1")
    let slashChat = Chat(session: slashSession, projectID: project.id, title: "Agy", model: "gemini-4-neon")
    model.state.chats.append(slashChat)
    model.chatID = slashChat.id
    #expect(model.canCompactCurrentChat)
    await model.compactCurrentChat()
    #expect(await slashStub.compactCalls.isEmpty)
    #expect(await slashStub.submittedPrompts == ["/compact"])
    await model.shutdown()
}

/// Codex with context compaction and Antigravity without it, both connected; no chat is open.
@MainActor private func remoteContextFixture(_ folder: URL) async throws
    -> (model: WorkspaceModel, project: Project, codex: CompactionStubAgent, agy: AgentConnectionID) {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var agyProfile = AgentIntegrationFactory.antigravityProfile
    agyProfile.installation = nil
    var codexProfile = AgentIntegrationFactory.codexProfile
    codexProfile.installation = nil
    let codex = CompactionStubAgent(connection: .originalCodex, capabilities: [.interactiveSessions, .modelDiscovery, .contextCompaction], models: [
        AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", isDefault: true, defaultEffort: "medium", efforts: ["low", "medium", "high"]),
    ])
    let agy = CompactionStubAgent(connection: agyProfile.connection, capabilities: [.interactiveSessions, .modelDiscovery], models: [
        AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini Neon", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high"]),
    ])
    let model = WorkspaceModel(agents: [
        AgentRegistration(profile: codexProfile, integration: codex, home: folder.appendingPathComponent("codex"),
                          generationHome: folder.appendingPathComponent("codex"), generationExecutable: nil),
        AgentRegistration(profile: agyProfile, integration: agy, home: folder.appendingPathComponent("agy"),
                          generationHome: folder.appendingPathComponent("agy"), generationExecutable: nil),
    ], store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
       capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
       summaryResources: nil, summaryHome: folder.appendingPathComponent("codex"),
       jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    model.state.projects = [project]
    await model.connect(.originalCodex)
    await model.connect(agyProfile.connection)
    return (model, project, codex, agyProfile.connection)
}

@Test @MainActor func remoteCompactRunsOnceAndOnlyForAnIdleChat() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-compact-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, codex, _) = try await remoteContextFixture(folder)
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "native-1")
    let chat = Chat(session: session, projectID: project.id, title: "Idle", model: "gpt-6.2-sol")
    model.state.chats = [chat]
    func command(project id: String = project.id.uuidString) throws -> RemoteCommand {
        try .compactChat(owner: "o", device: "d", project: id, chat: chat.id)
    }
    func refused(_ command: RemoteCommand) async -> Bool {
        do { _ = try await model.executeRemote(command); return false }
        catch RemoteFailure.invalidCommand { return true }
        catch { return false }
    }

    model.runs[chat.id, default: ChatRunState()].running = true
    #expect(await refused(try command()))
    model.runs[chat.id] = ChatRunState()
    model.runs[chat.id]?.sending = true
    #expect(await refused(try command()))
    model.runs[chat.id] = ChatRunState()
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: chat.id, projectID: project.id, text: "Next", model: "gpt-6.2-sol", effort: "medium")]
    #expect(await refused(try command()))
    model.state.queuedMessages = []
    #expect(await refused(try command(project: UUID().uuidString)))
    #expect(await codex.compactCalls.isEmpty)

    // Two requests at once: one compaction.
    let request = try command(), duplicate = try command()
    async let first = refused(request)
    async let second = refused(duplicate)
    let results = await [first, second]
    #expect(results.filter { $0 }.count == 1)
    #expect(await codex.compactCalls == [session])
    #expect(model.canCompactChat(chat.id) && model.chatID == nil)

    // A lost answer is reported as unknown and not repeated.
    await codex.loseAnswers(true)
    do {
        _ = try await model.executeRemote(try command())
        Issue.record("A lost answer was reported as success")
    } catch RemoteFailure.uncertain {}
    #expect(await codex.compactCalls.count == 2)
    await model.shutdown()
}

@Test @MainActor func remoteDefaultModelAppliesToTheProjectOrToAllProjects() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-default-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, _, agy) = try await remoteContextFixture(folder)
    model.state.defaultConnection = agy
    model.state.model = "old"
    func set(_ id: String, effort: String?, projectOnly: Bool) async throws -> String {
        try await model.executeRemote(.setDefaultModel(owner: "o", device: "d", project: project.id.uuidString, model: id, effort: effort, projectOnly: projectOnly))
    }
    await #expect(throws: RemoteFailure.self) { try await set("unknown", effort: nil, projectOnly: true) }
    await #expect(throws: RemoteFailure.self) { try await set("gpt-6.2-sol", effort: "extreme", projectOnly: true) }
    #expect(model.state.projects[0].chatModels == nil && model.state.model == "old")

    let codexKey = AgentConnectionID.originalCodex.agent.rawValue
    let agyKey = agy.agent.rawValue
    let second = Project(path: folder.appendingPathComponent("second").path)
    model.state.projects.append(second)
    let allProjectIDs: Set<String> = [project.id.uuidString, second.id.uuidString]

    // Project-only default on a non-default agent must be published for that project while other projects keep the app default.
    #expect(try await set("gpt-6.2-sol", effort: "high", projectOnly: true) == "submitted")
    #expect(model.state.projects[0].chatModels?[codexKey] == ModelChoice(model: "gpt-6.2-sol", effort: "high"))
    #expect(model.state.projects[0].defaultChatAgent == codexKey)
    #expect(model.state.model == "old" && model.state.defaultConnection == agy)
    let afterProjectDefault = await model.remoteSnapshot(projects: allProjectIDs)
    #expect(afterProjectDefault.projects.first { $0.id == project.id.uuidString }?.settings?.options.model == "gpt-6.2-sol")
    #expect(afterProjectDefault.projects.first { $0.id == project.id.uuidString }?.settings?.options.effort == "high")
    #expect(afterProjectDefault.projects.first { $0.id == second.id.uuidString }?.settings?.options.model == "gemini-4-neon")

    // Global default switches defaultConnection, persists effort for non-catalog agents, and clears the project's override.
    #expect(try await set("gpt-6.2-sol", effort: "low", projectOnly: false) == "submitted")
    #expect(model.state.projects[0].chatModels == nil && model.state.projects[0].defaultChatAgent == nil)
    #expect(model.state.model == "gpt-6.2-sol" && model.draftEffort == "low" && model.state.agentEfforts?[codexKey] == "low" && model.state.defaultConnection == .originalCodex)
    let afterCodexGlobal = await model.remoteSnapshot(projects: allProjectIDs)
    #expect(afterCodexGlobal.projects.first { $0.id == project.id.uuidString }?.newChatModels?.first?.id == "gpt-6.2-sol")
    #expect(afterCodexGlobal.projects.first { $0.id == project.id.uuidString }?.settings?.options.model == "gpt-6.2-sol")
    #expect(afterCodexGlobal.projects.first { $0.id == project.id.uuidString }?.settings?.options.effort == "low")

    // Global default for a session-models agent (Antigravity) persists both model and effort across projects.
    #expect(try await set("gemini-4-neon", effort: "high", projectOnly: false) == "submitted")
    #expect(model.state.defaultConnection == agy && model.state.agentModels?[agyKey] == "gemini-4-neon" && model.state.agentEfforts?[agyKey] == "high")
    let afterAgyGlobal = await model.remoteSnapshot(projects: allProjectIDs)
    #expect(afterAgyGlobal.projects.first { $0.id == project.id.uuidString }?.settings?.options.model == "gemini-4-neon")
    #expect(afterAgyGlobal.projects.first { $0.id == project.id.uuidString }?.settings?.options.effort == "high")
    #expect(afterAgyGlobal.projects.first { $0.id == second.id.uuidString }?.settings?.options.model == "gemini-4-neon")
    #expect(afterAgyGlobal.projects.first { $0.id == second.id.uuidString }?.settings?.options.effort == "high")
    await model.shutdown()
}

@Test @MainActor func remoteSnapshotPublishesContextNudgeAndCompactions() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-context-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, _, agy) = try await remoteContextFixture(folder)
    let source = AgentSessionReference(connection: agy, nativeID: "native-2")
    let open = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "native-1"), projectID: project.id, title: "Open", model: "gpt-6.2-sol")
    var stored = Chat(session: source, projectID: project.id, title: "Stored", model: "gemini-4-neon")
    let now = Date()
    stored.codingWorker = CodingWorkerState(id: "w", goal: "g", model: "m", effort: "high", maxTurns: 1, timeoutSeconds: 1, status: .completed,
                                            currentTurn: 1, startedAt: now, updatedAt: now)
    model.state.chats = [open, stored]
    try await model.store.save(model.state)
    model.chatID = open.id
    var compaction = TranscriptItem(id: "c", kind: "compaction", text: "", phase: "inProgress")
    compaction.compaction = ContextCompaction(before: 100, after: 20, trigger: "manual")
    let items = [TranscriptItem(id: "u", kind: "user", text: "Go"), compaction, TranscriptItem(id: "a", kind: "assistant", text: "Done")]
    model.items = items
    try await model.store.saveTranscript(LocalHistory.snapshot(conversation: stored.conversationID, source: source, items: items))
    func published(_ id: String) async throws -> RemoteChat {
        let cached = await model.remoteSnapshot(projects: [project.id.uuidString])
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false) == cached)
        return try #require(cached.chats.first { $0.id == id })
    }

    let marker = RemoteCompactionMarker(id: "c", afterMessageID: "u", before: 100, after: 20, trigger: "manual", inProgress: true)
    #expect(try await published(open.id).compactions == [marker])
    #expect(try await published(stored.id).compactions == [marker])
    #expect(try await published(stored.id).context == nil)
    #expect(try await published(stored.id).messages.map(\.id) == ["u", "a"])
    // A store without a cached transcript reads the markers from the file.
    await model.store.flushTranscripts()
    let reader = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    #expect(try await reader.recentMessagesAndPlan(conversationID: stored.id, limit: 20).compactions == [marker])

    // The nudge follows the bar of the Mac: the same tokens, agent, worker and dismissal.
    let usage = UsageSnapshot(last: HighContextNudgePolicy.contextThresholdTokens, window: 1_000_000)
    model.activity.replaceUsage([open.id: usage, stored.id: usage])
    let context = try #require(try await published(stored.id).context)
    #expect(context.percent == 25 && context.canCompact == true && context.nudgeNewChat == true && context.nudgeTokensText == "250k")
    #expect(try await published(open.id).context?.nudgeNewChat == nil)
    model.runs[stored.id, default: ChatRunState()].running = true
    let working = try #require(try await published(stored.id).context)
    #expect(working.canCompact == nil && working.nudgeNewChat == nil)
    model.runs[stored.id] = ChatRunState()
    model.dismissHighContextNudge(for: stored.id)
    #expect(try await published(stored.id).context?.nudgeNewChat == nil)
    await model.shutdown()
}

private struct DeterministicPRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
    mutating func nextBool() -> Bool { (next() & 1) == 1 }
}

@Test @MainActor func remoteSnapshotCacheMatchesUncachedAcrossRandomizedFieldMutations() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-diff-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")),
                          summaryResources: nil,
                          jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    let codexConn = AgentConnectionID.originalCodex
    let now = Date(timeIntervalSince1970: 1_770_000_000)

    var c1 = Chat(session: AgentSessionReference(connection: codexConn, nativeID: "n1"), projectID: project.id, title: "Alpha", model: "gpt-6.2-sol")
    c1.updated = now
    var c2 = Chat(session: AgentSessionReference(connection: codexConn, nativeID: "n2"), projectID: project.id, title: "Beta", model: "gpt-6.2-astra")
    c2.updated = now.addingTimeInterval(-60)
    var c3 = Chat(id: "c3-sched", projectID: project.id, title: "Gamma", model: "gpt-6.2-sol")
    c3.updated = now.addingTimeInterval(-120)

    model.state.projects = [project]
    model.state.chats = [c1, c2, c3]
    try await model.store.save(model.state)
    model.chatID = c1.id
    model.items = [
        TranscriptItem(id: "u1", kind: "user", text: "Hello"),
        TranscriptItem(id: "a1", kind: "assistant", text: "World"),
    ]
    try await model.store.saveTranscript(AgentTranscriptSnapshot(
        conversation: ConversationID(c2.id),
        source: c2.nativeSession!,
        revision: "r0",
        capturedAt: now,
        completeness: .complete,
        items: [
            AgentTranscriptItem(id: "u2", kind: .user, text: "Stored question"),
            AgentTranscriptItem(id: "a2", kind: .assistant, text: "Stored answer"),
        ]
    ))
    model.agentStates[codexConn] = {
        var state = model.agentState(codexConn)
        state.connected = true
        state.authenticated = true
        state.models = [
            AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", isDefault: true, defaultEffort: "medium", efforts: ["low", "medium", "high"]),
            AgentModelInfo(id: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", isDefault: false, defaultEffort: "high", efforts: ["medium", "high"]),
        ]
        return state
    }()

    let projects: Set<String> = [project.id.uuidString]
    let initialCached = await model.remoteSnapshot(projects: projects, useCache: true)
    let initialUncached = await model.remoteSnapshot(projects: projects, useCache: false)
    #expect(initialCached == initialUncached)
    #expect(model.remoteChatCache.count == 3)

    // Repeat without changes: every chat hits cache and matches uncached identically.
    let repeatCached = await model.remoteSnapshot(projects: projects, useCache: true)
    #expect(repeatCached == initialUncached)
    #expect(repeatCached.chats.count == 3)

    var rng = DeterministicPRNG(seed: 0x51A7_2026_002A)
    for round in 0..<35 {
        let chatIndex = rng.nextInt(model.state.chats.count)
        let targetID = model.state.chats[chatIndex].id
        switch round % 14 {
        case 0:
            model.state.chats[chatIndex].title = "Title-\(round)"
            model.state.chats[chatIndex].updated = now.addingTimeInterval(Double(round * 5))
        case 1:
            model.state.chats[chatIndex].pinned = rng.nextBool()
            model.state.chats[chatIndex].keepActive = rng.nextBool()
            model.state.chats[chatIndex].sidebarOrder = rng.nextBool() ? round : nil
        case 2:
            model.state.chats[chatIndex].unreadCompletionID = rng.nextBool() ? "turn:\(targetID):t\(round)" : nil
            model.state.chats[chatIndex].webSince = rng.nextBool() ? Date() : nil
            model.state.chats[chatIndex].chatSearch = rng.nextBool() ? true : nil
        case 3:
            model.state.chats[chatIndex].model = rng.nextBool() ? "gpt-6.2-sol" : "gpt-6.2-astra"
            model.state.chats[chatIndex].effort = rng.nextBool() ? "high" : nil
            model.state.chats[chatIndex].roleID = rng.nextBool() ? AgentRoleID.fullOperator : nil
            model.state.chats[chatIndex].roleAddOns = rng.nextBool() ? [RoleAddOn.mail.rawValue] : nil
        case 4:
            if targetID == model.chatID {
                model.items.append(TranscriptItem(id: "m-\(round)", kind: round.isMultiple(of: 2) ? "user" : "assistant",
                                                  text: String(repeating: "Word \(round). ", count: 10)))
            } else {
                let source = model.state.chats[chatIndex].nativeSession ?? AgentSessionReference(connection: codexConn, nativeID: targetID)
                try await model.store.saveTranscript(AgentTranscriptSnapshot(
                    conversation: ConversationID(targetID),
                    source: source,
                    revision: "r-\(round)",
                    capturedAt: now,
                    completeness: .complete,
                    items: [
                        AgentTranscriptItem(id: "su-\(round)", kind: .user, text: "Prompt \(round)"),
                        AgentTranscriptItem(id: "sa-\(round)", kind: .assistant, text: "Reply \(round)"),
                    ]
                ))
            }
        case 5:
            var run = model.runs[targetID] ?? ChatRunState()
            run.running = rng.nextBool()
            run.turnID = run.running ? "turn-\(round)" : nil
            run.sending = rng.nextBool()
            run.queuePaused = rng.nextBool()
            model.runs[targetID] = run
            if let turnID = run.turnID {
                model.turnStarts[targetID + ":" + turnID] = now.addingTimeInterval(Double(round))
                model.activity.setStatus("Running step \(round)", for: targetID)
                var progress = TurnProgressState(turnID: turnID, startedAt: now)
                progress.activeToolTitle = "Tool \(round)"
                model.activity.setTurnProgress(progress, for: targetID)
            } else {
                model.activity.setStatus(nil, for: targetID)
                model.activity.setTurnProgress(nil, for: targetID)
            }
        case 6:
            let session = model.state.chats[chatIndex].nativeSession ?? AgentSessionReference(connection: codexConn, nativeID: targetID)
            if rng.nextBool() {
                let approval = PendingAction(
                    interaction: AgentInteraction(id: UUID(), session: session, turn: nil, kind: .approval(canAllow: true), reason: nil,
                                                  details: "Allow command \(round)", canAllowTurn: true, canAllowChat: rng.nextBool()),
                    threadID: targetID
                )
                model.pending = [approval]
            } else {
                let question = AgentInteraction.Field(id: "q1", text: "Choose?", options: [.init(label: "A")], secret: false, required: true)
                model.pending = [PendingAction(
                    interaction: AgentInteraction(id: UUID(), session: session, turn: nil, kind: .questions([question]), reason: nil, details: "Q"),
                    threadID: targetID
                )]
            }
        case 7:
            model.state.queuedMessages = (0..<(1 + rng.nextInt(4))).map { i in
                QueuedMessage(id: i == 0 ? WorkspaceModel.phoneQueuePrefix + "cmd-\(round)" : "local-\(round)-\(i)",
                              threadID: targetID, projectID: project.id, text: "Queued \(round)-\(i)",
                              model: "gpt-6.2-sol", effort: "medium")
            }
        case 8:
            let stage = CrossReviewStage(kind: .draft, status: .completed, startedAt: now, finishedAt: now.addingTimeInterval(10),
                                         summary: "Summary \(round)", model: "gpt-6.2-sol", effort: "high")
            let reviewRound = CrossReviewRound(number: 1, reviewerModel: "gpt-6.2-astra", reviewerEffort: "medium",
                                               draft: stage, review: stage, feedback: stage)
            model.state.chats[chatIndex].crossReview = CrossReviewState(
                id: "cr-\(round)", task: "Task \(round)", totalRounds: 1, currentRound: 1, status: .completed,
                authorModel: "gpt-6.2-sol", authorEffort: "high", defaultReviewerModel: "gpt-6.2-astra",
                defaultReviewerEffort: "medium", startedAt: now, updatedAt: now.addingTimeInterval(Double(round)),
                rounds: [reviewRound]
            )
        case 9:
            var agentState = model.agentState(codexConn)
            agentState.connected = rng.nextBool()
            agentState.models = [
                AgentModelInfo(id: "gpt-6.2-sol", displayName: "Sol v\(round)", isDefault: true, defaultEffort: "medium", efforts: ["medium", "high"]),
                AgentModelInfo(id: "gpt-6.2-astra", displayName: "Astra v\(round)", isDefault: false, defaultEffort: "high", efforts: ["high"]),
            ]
            model.agentStates[codexConn] = agentState
        case 10:
            model.state.projects[0].chatRoleID = rng.nextBool() ? AgentRoleID.fullOperator : AgentRoleID.developer
            model.state.projects[0].chatRoleAddOns = rng.nextBool() ? [RoleAddOn.mail.rawValue] : []
        case 11:
            model.state.chats[chatIndex].scheduledRecord = rng.nextBool() ? UUID() : nil
        case 12:
            model.pending = []
            model.state.queuedMessages = []
        default:
            model.state.chats[chatIndex].archived = false
        }

        let cached = await model.remoteSnapshot(projects: projects, useCache: true)
        let uncached = await model.remoteSnapshot(projects: projects, useCache: false)
        #expect(cached == uncached, "Mismatch on mutation round \(round)")
        #expect(cached.chats.count == model.state.chats.filter { !$0.isArchived }.count)
    }
}

@Test @MainActor func remoteSnapshotPublishesTheLatestPlanOfActiveAndStoredIdleChats() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-plan-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("metadata.sqlite")
    let model = WorkspaceModel(store: AppStore(file: file), summaryResources: nil,
                               jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    let active = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "n1"), projectID: project.id, title: "Active", model: "gpt-6.2-sol")
    let stored = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "n2"), projectID: project.id, title: "Stored", model: "gpt-6.2-sol")
    model.state.projects = [project]
    model.state.chats = [active, stored]
    try await model.store.save(model.state)
    model.chatID = active.id

    func plan(_ title: String, _ status: AgentPlan.Entry.Status) -> AgentPlan { AgentPlan(entries: [.init(content: title, status: status)]) }
    func published(_ id: String) async throws -> RemoteChat {
        let cached = await model.remoteSnapshot(projects: [project.id.uuidString])
        let uncached = await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false)
        #expect(cached == uncached)
        return try #require(cached.chats.first { $0.id == id })
    }
    let source = try #require(stored.nativeSession)
    model.items = [TranscriptItem(id: "u1", kind: "user", text: "Go"), plan("Old", .completed).transcriptItem(turn: "t1"),
                   plan("Build", .inProgress).transcriptItem(turn: "t2")]
    try await model.store.saveTranscript(LocalHistory.snapshot(conversation: stored.conversationID, source: source, items: [
        TranscriptItem(id: "u2", kind: "user", text: "Go"), plan("Ship", .skipped).transcriptItem(turn: "s1"),
        TranscriptItem(id: "a2", kind: "assistant", text: "Done"),
    ]))

    let first = try await published(active.id)
    #expect(!first.running && first.plan == RemoteChatPlan(plan: plan("Build", .inProgress), turnID: "t2"))
    #expect(try await published(stored.id).plan == RemoteChatPlan(plan: plan("Ship", .skipped), turnID: "s1"))

    // Only the plan changes: both cached chats must be rebuilt.
    model.items[2] = plan("Build", .failed).transcriptItem(turn: "t2")
    #expect(try await published(active.id).plan?.steps.map(\.status) == ["failed"])
    try await model.store.recordTranscriptItem(plan("Ship", .completed).transcriptItem(turn: "s1"), conversationID: stored.id, source: source)
    #expect(try await published(stored.id).plan?.steps.map(\.status) == ["completed"])

    // A store that has not cached the transcript reads the same plan from the file.
    await model.store.flushTranscripts()
    let reader = AppStore(file: file)
    let light = try await reader.recentMessagesAndPlan(conversationID: stored.id, limit: 20)
    #expect(light.plan?.plan == plan("Ship", .completed) && light.plan?.turnID == "s1")
    #expect(light.messages.map(\.id) == ["u2", "a2"])
}

@Test @MainActor func remoteSnapshotGoldenWireFormatPreservesWebPWAContract() async throws {
    let model = WorkspaceModel()
    let projectID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    var project = Project(path: "/tmp/golden-project")
    project.id = projectID
    project.name = "Golden Project"
    let fixedDate = Date(timeIntervalSince1970: 1_770_000_000)

    var chat = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "native-golden"),
                    projectID: projectID, title: "Golden Chat", model: "gpt-6.2-sol")
    chat.id = "chat-golden-1"
    chat.updated = fixedDate
    chat.pinned = true
    chat.keepActive = true
    chat.sidebarOrder = 2
    chat.unreadCompletionID = "turn:chat-golden-1:t1"
    chat.webSince = Date()

    model.state.projects = [project]
    model.state.chats = [chat]
    model.chatID = chat.id
    let longText = "Intro paragraph.\n\n1. First item\n2. Second item\n\n" + String(repeating: "Sentence here. ", count: 200)
    model.items = [
        TranscriptItem(id: "m1", kind: "user", text: "Hello web"),
        TranscriptItem(id: "m2", kind: "assistant", text: longText),
    ]
    var run = ChatRunState()
    run.running = true
    run.turnID = "t1"
    model.runs[chat.id] = run
    model.turnStarts[chat.id + ":t1"] = fixedDate
    model.activity.setStatus("Running tests", for: chat.id)
    var goldenState = model.agentState(.originalCodex)
    goldenState.connected = true
    goldenState.authenticated = true
    goldenState.models = [AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", isDefault: true, defaultEffort: "medium", efforts: ["medium", "high"])]
    model.agentStates[.originalCodex] = goldenState

    let snapshot = await model.remoteSnapshot(projects: [projectID.uuidString])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(snapshot)
    let jsonObject = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])

    // Verify top-level Web/PWA wire contract keys.
    #expect(Set(jsonObject.keys).isSuperset(of: ["projects", "chats"]))
    let jsonProjects = try #require(jsonObject["projects"] as? [[String: Any]])
    #expect(jsonProjects.count == 1)
    let jsonProject = jsonProjects[0]
    #expect(jsonProject["id"] as? String == projectID.uuidString)
    #expect(jsonProject["name"] as? String == "Golden Project")
    #expect(jsonProject["canCreateChat"] as? Bool == true)
    #expect(jsonProject["models"] != nil)
    #expect(jsonProject["newChatModels"] != nil)
    #expect(jsonProject["settings"] != nil)

    let jsonChats = try #require(jsonObject["chats"] as? [[String: Any]])
    #expect(jsonChats.count == 1)
    let jsonChat = jsonChats[0]
    #expect(jsonChat["id"] as? String == "chat-golden-1")
    #expect(jsonChat["project"] as? String == projectID.uuidString)
    #expect(jsonChat["title"] as? String == "Golden Chat")
    #expect(jsonChat["running"] as? Bool == true)
    #expect(jsonChat["turn"] as? String == "t1")
    #expect(jsonChat["activity"] as? String == "Running tests")
    #expect(jsonChat["runningSince"] as? String != nil)
    #expect(jsonChat["pinned"] as? Bool == true)
    #expect(jsonChat["keepActive"] as? Bool == true)
    #expect(jsonChat["sidebarOrder"] as? Int == 2)
    #expect(jsonChat["unread"] as? Bool == true)
    #expect(jsonChat["unreadCompletionID"] as? String == "turn:chat-golden-1:t1")
    #expect(jsonChat["web"] as? Bool == true)
    #expect(jsonChat["agent"] as? String == "codex")
    #expect(jsonChat["canQueue"] as? Bool == true)
    #expect(jsonChat["canInterrupt"] as? Bool == true)
    #expect(jsonChat["supportsPhotos"] as? Bool == true)
    #expect(jsonChat["settings"] != nil)

    let jsonMessages = try #require(jsonChat["messages"] as? [[String: Any]])
    #expect(jsonMessages.count == 2)
    #expect(jsonMessages[0]["id"] as? String == "m1")
    #expect(jsonMessages[0]["role"] as? String == "user")
    #expect(jsonMessages[0]["text"] as? String == "Hello web")
    #expect(jsonMessages[1]["id"] as? String == "m2")
    #expect(jsonMessages[1]["truncated"] as? Bool == true)
    #expect((jsonMessages[1]["text"] as? String ?? "").count <= RemoteMessage.textLimit)

    // Exact round-trip fidelity.
    let decoded = try JSONDecoder().decode(RemoteSnapshot.self, from: encoded)
    #expect(decoded == snapshot)

    // Verify static regexes in RemoteMessage.clip preserve ordered-list & sentence-boundary clipping.
    let listDoc = String(repeating: "a", count: 900) + "\n12. Next item\n" + String(repeating: "b", count: 1500)
    #expect(RemoteMessage.clip(listDoc, limit: 2000) == String(repeating: "a", count: 900))
    let sentenceDoc = String(repeating: "word ", count: 220) + "Done! " + String(repeating: "tail ", count: 300)
    #expect(RemoteMessage.clip(sentenceDoc, limit: 2000).hasSuffix("Done!"))
}

private final class BlockingPublishProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var blockedHost: String?
    nonisolated(unsafe) static var onPatchStarted: (() -> Void)?
    nonisolated(unsafe) static var releaseSemaphore: DispatchSemaphore?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == blockedHost
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        if url.path.contains("patch_remote_snapshot") {
            Self.onPatchStarted?()
            Self.releaseSemaphore?.wait()
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test @MainActor func mobileRemoteHostPublishGenerationRejectsStaleAckAndReconcilesOnReconnectAndNewDevice() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-gen-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: folder.path)
    var chat = Chat(id: "c-web", projectID: project.id, title: "Web Chat", model: "m")
    chat.updated = Date()
    chat.webSince = chat.updated
    model.state.projects = [project]
    model.state.chats = [chat]
    model.chatID = chat.id
    model.items = [TranscriptItem(id: "m1", kind: "assistant", text: "Initial reply")]

    let recorder = PushRecorder()
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    let api = try pushAPI(recorder, host: hostName)
    defer { PushURLProtocol.registry.set(hostName, nil) }

    let deviceA = UUID().uuidString.lowercased()
    let remoteHost = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"),
                                      configFile: folder.appendingPathComponent("config.json"))
    remoteHost.attachForTesting(model: model, api: api, device: deviceA, webReady: true)

    // 1. First publish populates lastPublished and webPublishCache.
    try await remoteHost.publishCurrentNow()
    let firstGen = remoteHost.publishGeneration
    #expect(firstGen >= 1)
    #expect(remoteHost.lastPublishedSnapshot?.chats.map(\.id) == ["c-web"])
    #expect(remoteHost.webPublishCacheCount == 1)
    let countAfterFirst = recorder.lock.withLock { recorder.requests.count }
    #expect(countAfterFirst >= 2)

    // 2. Second publish with no changes hits cache and sends 0 network requests.
    try await remoteHost.publishCurrentNow()
    #expect(recorder.lock.withLock { recorder.requests.count } == countAfterFirst)

    // 3. Reconnect (invalidatePublishState) bumps generation and forces full reconcile (previous == nil).
    let genBeforeReconnect = remoteHost.publishGeneration
    remoteHost.invalidatePublishState()
    #expect(remoteHost.publishGeneration > genBeforeReconnect)
    #expect(remoteHost.lastPublishedSnapshot == nil)
    try await remoteHost.publishCurrentNow()
    #expect(recorder.lock.withLock { recorder.requests.count } > countAfterFirst)
    #expect(remoteHost.lastPublishedSnapshot?.chats.map(\.id) == ["c-web"])

    // 4. Switching to a new device forces full reconcile.
    let countBeforeNewDevice = recorder.lock.withLock { recorder.requests.count }
    let deviceB = UUID().uuidString.lowercased()
    remoteHost.attachForTesting(model: model, api: api, device: deviceB, webReady: true)
    #expect(remoteHost.lastPublishedSnapshot == nil)
    try await remoteHost.publishCurrentNow()
    #expect(recorder.lock.withLock { recorder.requests.count } > countBeforeNewDevice)

    // 5. Stale in-flight ACK cannot overwrite state after publishGeneration advances.
    let blockHost = "blocking-" + UUID().uuidString.lowercased() + ".invalid"
    let startedSem = DispatchSemaphore(value: 0)
    let releaseSem = DispatchSemaphore(value: 0)
    BlockingPublishProtocol.blockedHost = blockHost
    BlockingPublishProtocol.onPatchStarted = { startedSem.signal() }
    BlockingPublishProtocol.releaseSemaphore = releaseSem
    defer {
        BlockingPublishProtocol.blockedHost = nil
        BlockingPublishProtocol.onPatchStarted = nil
        BlockingPublishProtocol.releaseSemaphore = nil
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BlockingPublishProtocol.self]
    let sessionData = try JSONSerialization.data(withJSONObject: ["access_token": "a", "refresh_token": "r",
        "expires_at": Date().timeIntervalSince1970 + 3600, "user": ["id": "11111111-1111-1111-1111-111111111111"]])
    let blockingAPI = try RemoteAPI(url: "https://" + blockHost, key: "sb_publishable_fixture",
                                    transport: URLSession(configuration: config),
                                    storage: RemoteSessionStorage(read: { _ in sessionData }, write: { _, _ in }))
    remoteHost.attachForTesting(model: model, api: blockingAPI, device: deviceB, webReady: false)
    remoteHost.invalidatePublishState()

    let inFlight = Task { @MainActor in
        try await remoteHost.publishCurrentNow()
    }
    // Wait until patch_remote_snapshot is in-flight off-main, then invalidate (simulating reconnect).
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            startedSem.wait()
            continuation.resume()
        }
    }
    remoteHost.invalidatePublishState()
    let invalidatedGen = remoteHost.publishGeneration
    releaseSem.signal()
    try await inFlight.value
    #expect(remoteHost.publishGeneration == invalidatedGen)
    #expect(remoteHost.lastPublishedSnapshot == nil)
}

@Test @MainActor func overviewAndAKeptProjectListWaitForTheirSchema() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-overview-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    var project = Project(path: folder.path); project.overview = OverviewModule(enabled: true)
    model.state.projects = [project]
    model.state.chats = [Chat(id: "c", projectID: project.id, title: "First", model: "m")]
    let host = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"), configFile: folder.appendingPathComponent("config.json"))
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    defer { PushURLProtocol.registry.set(hostName, nil) }
    let api = try pushAPI(PushRecorder(), host: hostName), device = UUID().uuidString.lowercased()

    host.attachForTesting(model: model, api: api, device: device)
    try await host.publishCurrentNow()
    #expect(host.lastPublishedSnapshot?.projects.first?.overview == nil)
    host.attachForTesting(model: model, api: api, device: device, overviewReady: true)
    try await host.publishCurrentNow()
    #expect(host.lastPublishedSnapshot?.projects.first?.overview != nil)
}

@Test @MainActor func mobileRemoteHostOffMainIOHasZeroMainThreadHits() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-offmain-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: folder.path)
    var chat = Chat(id: "c-io", projectID: project.id, title: "IO Chat", model: "m")
    chat.updated = Date()
    chat.webSince = chat.updated
    model.state.projects = [project]
    model.state.chats = [chat]
    model.chatID = chat.id
    var ioItem = TranscriptItem(id: "m1", kind: "assistant", text: "Off-main test")
    ioItem.turnID = "turn-io"
    model.items = [ioItem]

    let recorder = PushRecorder()
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    let api = try pushAPI(recorder, host: hostName)
    defer { PushURLProtocol.registry.set(hostName, nil) }

    let remoteHost = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"),
                                      configFile: folder.appendingPathComponent("config.json"))
    remoteHost.attachForTesting(model: model, api: api, device: UUID().uuidString.lowercased(), webReady: true, attachmentsReady: true)

    Perf.resetMainThreadIOCounts()
    try await remoteHost.publishCurrentNow()
    _ = await RemoteSlideArchive.shared.slides(scope: project.id.uuidString + "/" + chat.id, turn: "turn-io")
    _ = await RemoteSlideArchive.shared.slides(scope: project.id.uuidString + "/" + chat.id, turn: "turn-io")

    let counts = Perf.mainThreadIOSnapshot()
    #expect(counts["MobileRemoteHost.publishWeb"] == nil)
    #expect(counts["RemoteAttachmentInbox.statuses"] == nil)
    #expect(counts["RemoteSlideArchive.slides"] == nil)

    // The published version follows the cloud schema: any-file uploads stay off until it returns 2.
    #expect(remoteHost.lastPublishedSnapshot?.projects.first?.attachmentVersion == 1)
    remoteHost.attachForTesting(model: model, api: api, attachmentSchemaVersion: 2)
    try await remoteHost.publishCurrentNow()
    #expect(remoteHost.lastPublishedSnapshot?.projects.first?.attachmentVersion == 2)
}

@Test @MainActor func mobileRemoteOffMainWorkersPassUnderAssertOffMain() async {
    let projectID = UUID()
    let chatID = "offmain-" + UUID().uuidString
    let statuses = await RemoteAttachmentInbox.loadStatuses(project: projectID, root: "/tmp", chat: chatID)
    #expect(statuses.isEmpty)
    let slides = await RemoteSlideArchive.shared.slides(scope: projectID.uuidString + "/" + chatID, turn: "turn-1")
    #expect(slides.isEmpty)
    let prepared = await MobileRemoteHost.prepareWebMessages(
        stored: [.init(id: "m1", role: "assistant", text: "Hello", turnID: "turn-1")],
        live: [],
        limit: 10,
        previousSeqs: [:]
    )
    #expect(prepared.messages.count == 1)
    #expect(prepared.turnByMessage["m1"] == "turn-1")
}

@Test @MainActor func theWebGetsAutonomyEventsOnlyOfSharedProjects() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), summaryResources: nil,
                               jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    model.settingsProposalDirectory = root.appendingPathComponent("requests")
    let projects = ["private", "first", "second"].map { Project(path: root.appendingPathComponent($0).path) }
    model.state.projects = projects
    model.state.chats = [("secret", 0), ("work", 2)].map { Chat(id: $0.0, projectID: projects[$0.1].id, title: $0.0, model: "") }
    let events: [OverviewAutonomyEvent] = [
        .init(episodeKey: "a", kind: .userDecision, tone: .warning, title: "Private", projectID: projects[0].id, needsAttention: true),
        .init(episodeKey: "b", kind: .userDecision, tone: .critical, title: "Whole app", needsAttention: true),
        .init(episodeKey: "c", kind: .userDecision, tone: .warning, title: "Stopped", detail: "Why", projectID: projects[2].id, chatID: "work", planID: "p", needsAttention: true),
        .init(episodeKey: "d", kind: .digest, tone: .success, title: "Finished", projectID: projects[2].id, chatID: "secret"),
        .init(episodeKey: "e", kind: .routineFailed, tone: .warning, title: "Settled", projectID: projects[2].id, needsAttention: true, resolvedAt: Date()),
        .init(episodeKey: "f", kind: .queueBlocked, tone: .warning, title: "Operational", projectID: projects[2].id, needsAttention: true),
    ]
    for event in events { try #require(await model.autonomyIntake.recordOverviewEvent(event) != nil) }

    let shared = Set(projects.dropFirst().map(\.id.uuidString)), snapshot = await model.remoteSnapshot(projects: shared)
    let first = try #require(snapshot.projects.first { $0.name == "first" }), second = try #require(snapshot.projects.first { $0.name == "second" })
    #expect(snapshot.projects.count == 2 && first.autonomyEvents?.map(\.title) == ["Whole app"] && first.waiting?.map(\.kind) == ["autonomyEvent"])
    #expect(Set(second.autonomyEvents?.map(\.title) ?? []) == ["Stopped", "Finished", "Settled", "Operational"] && second.waiting?.map(\.title) == ["Stopped"])
    let stopped = try #require(second.autonomyEvents?.first { $0.title == "Stopped" })
    #expect(stopped.kind == "userDecision" && stopped.detail == "Why" && stopped.chatID == "work" && stopped.canRestoreChat == true && stopped.planID == "p" && stopped.resolved == nil)
    #expect(second.waiting?.first?.chat == "work" && second.waiting?.first?.state == "warning" && second.waiting?.first?.id == stopped.id)
    #expect(second.autonomyEvents?.filter(\.needsAttention).map(\.title) == ["Stopped"])
    // A chat of a project that is not shared is not named.
    #expect(second.autonomyEvents?.first { $0.title == "Finished" }?.chatID == nil && second.autonomyEvents?.first { $0.title == "Settled" }?.resolved == true)
    #expect(model.remoteWaitingCount(shared) == 2 && model.remoteWaitingCount([]) == 0)
}

@Test @MainActor func theWebShowsWhatTheCoordinatorAsksToDecideButNotItsReplies() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    model.settingsProposalDirectory = root.appendingPathComponent("requests")
    model.state.projects = [project]
    model.state.chats = ["coordinator", "ordinary"].map { id in
        var chat = Chat(id: id, projectID: project.id, title: id, model: "")
        chat.turnCheck = TurnCheck(checkedUpdatedAt: chat.updated, waits: true, summary: "Which one?")
        return chat
    }
    model.state.chats[0].coordinator = true
    func state(_ id: String = "coordinator") async throws -> RemoteChatState {
        try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first { $0.id == id }?.state)
    }
    let quiet = try await state(), ordinary = try await state("ordinary")
    #expect(quiet.section == "done" && quiet.reason == nil)
    #expect(ordinary.section == "waiting" && ordinary.reason == "reply")

    let session = try #require(model.state.chats[0].nativeSession)
    let requests: [(AgentInteraction.Kind, String)] = [(.approval(canAllow: true), "approval"), (.questions([]), "question")]
    for (kind, reason) in requests {
        model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t", kind: kind, reason: nil, details: "rm"), threadID: "coordinator")]
        let asks = try await state()
        #expect(asks.section == "waiting" && asks.reason == reason)
    }
    model.pending = []
    var change = SettingsProposal.Change(project: project.path); change.addPresets = ["swift"]
    // The snapshot reads the requests from the inbox again.
    let request = model.settingsProposalDirectory.appendingPathComponent("request.json")
    try FileManager.default.createDirectory(at: model.settingsProposalDirectory, withIntermediateDirectories: true)
    try JSONEncoder().encode(SettingsProposal(chat: "coordinator", reason: "Build", changes: [change])).write(to: request)
    let access = try await state()
    #expect(access.section == "waiting" && access.reason == "approval")
    try FileManager.default.removeItem(at: request)
    model.state.chats[0].lastTurnFailed = true
    #expect(try await state().reason == "failed")
}

@Test @MainActor func theWebCannotUnprotectTheCoordinatorOrChangeItsBuildCheck() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("scripts/verify-project.py"))
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    model.state.projects = [project]
    model.state.chats = ["coordinator", "ordinary"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.state.chats[0].coordinator = true
    for index in model.state.chats.indices { model.state.chats[index].keepActive = true }
    let owner = UUID().uuidString.lowercased(), device = UUID().uuidString.lowercased()
    func keep(_ chat: String, _ enabled: Bool) async throws -> String {
        try await model.executeRemote(.setKeepActive(owner: owner, device: device, project: project.id.uuidString, chat: chat, enabled: enabled))
    }
    func skip(_ chat: String, _ skip: Bool) async throws -> String {
        try await model.executeRemote(.setSkipVerifyBuild(owner: owner, device: device, project: project.id.uuidString, chat: chat, skip: skip))
    }
    let isInvalidCommand: (any Error) -> Bool = { if case RemoteFailure.invalidCommand = $0 { true } else { false } }
    await #expect { _ = try await keep("coordinator", false) } throws: { isInvalidCommand($0) }
    await #expect { _ = try await skip("coordinator", true) } throws: { isInvalidCommand($0) }
    await #expect { _ = try await skip("coordinator", false) } throws: { isInvalidCommand($0) }
    #expect(model.state.chats[0].keepActive == true && model.state.chats[0].skipVerifyBuild == nil)
    #expect(try await keep("coordinator", true) == "submitted")
    #expect(try await keep("ordinary", false) == "submitted")
    #expect(try await skip("ordinary", true) == "submitted")
    #expect(model.state.chats[1].keepActive == nil && model.state.chats[1].skipVerifyBuild == true)
}

/// A host whose saved configuration has access turned on (or off), with a scripted client.
@MainActor private func problemHost(_ folder: URL, active: Bool = true, extra: [String: Any] = [:],
                                    makeClient: @escaping (String, String) throws -> RemoteAPI) throws -> MobileRemoteHost {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let config = folder.appendingPathComponent("remote.json")
    let values: [String: Any] = ["url": "https://example.invalid", "key": "sb_publishable_fixture",
                                 "device": UUID().uuidString.lowercased(), "active": active]
    try JSONSerialization.data(withJSONObject: values.merging(extra) { $1 }).write(to: config)
    return MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"), configFile: config, makeClient: makeClient)
}
private func storedClient(_ session: Data?) throws -> RemoteAPI {
    try RemoteAPI(url: "https://example.invalid", key: "sb_publishable_fixture",
                  storage: RemoteSessionStorage(read: { _ in session }, write: { _, _ in }))
}

@Test @MainActor func remoteProblemIndicatorIgnoresTransientStatesAndShowsTerminalOnes() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let host = try problemHost(folder) { _, _ in try storedClient(nil) }
    #expect(host.active && !host.showsProblemIndicator)
    for state in [RemoteConnectionState.connecting, .subscribing, .syncing, .connected, .offline, .retrying, .stopped] {
        host.connectionChanged(state)
        #expect(!host.showsProblemIndicator && !host.needsReauth, "\(state)")
        host.connectionFailed(URLError(.notConnectedToInternet))
        #expect(host.statusFailed && !host.showsProblemIndicator, "\(state) with an error")
    }
    host.connectionChanged(.failed)
    #expect(host.showsProblemIndicator && !host.needsReauth)
    host.connectionChanged(.connected)
    #expect(!host.showsProblemIndicator)

    host.connectionChanged(.authenticationRequired)
    #expect(host.showsProblemIndicator && host.needsReauth)
    // A new attempt does not prove that the session works; a connection does.
    host.connectionChanged(.connecting)
    #expect(host.showsProblemIndicator && host.needsReauth)
    host.connectionChanged(.connected)
    #expect(!host.showsProblemIndicator && !host.needsReauth)

    host.connectionChanged(.authenticationRequired)
    await host.turnOff()
    #expect(!host.active && !host.needsReauth && !host.showsProblemIndicator && host.connectionState == .stopped)
}

@Test @MainActor func remoteStartupFailureShowsTheIndicatorUntilAccessIsEnabledOrTurnedOff() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let session = try JSONSerialization.data(withJSONObject: ["access_token": "a", "refresh_token": "r",
        "expires_at": Date().timeIntervalSince1970 + 3600, "user": ["id": "11111111-1111-1111-1111-111111111111"]])
    var failure: (any Error)? = RemoteFailure.keychain(-25293)
    let host = try problemHost(folder) { _, _ in
        if let failure { throw failure }
        return try storedClient(session)
    }
    await host.restoreOnLaunch(model: model)
    #expect(host.startupFailed && !host.needsReauth && host.showsProblemIndicator && !host.enabled)
    failure = RemoteFailure.signedOut
    await host.enable(model: model)
    #expect(host.startupFailed && host.needsReauth && host.showsProblemIndicator)

    failure = nil
    await host.enable(model: model)
    #expect(host.enabled && !host.startupFailed && !host.needsReauth && !host.showsProblemIndicator)
    await host.disable()
    #expect(host.active && host.connectionState == .stopped && !host.showsProblemIndicator)

    let signedOut = try problemHost(folder.appendingPathComponent("signed-out")) { _, _ in try storedClient(nil) }
    await signedOut.restoreOnLaunch(model: model)
    #expect(signedOut.startupFailed && signedOut.needsReauth && signedOut.showsProblemIndicator)
    await signedOut.turnOff()
    #expect(!signedOut.startupFailed && !signedOut.needsReauth && !signedOut.showsProblemIndicator)

    // Access the user never turned on fails in Settings only.
    let off = try problemHost(folder.appendingPathComponent("off"), active: false) { _, _ in try storedClient(nil) }
    await off.enable(model: model)
    #expect(off.startupFailed && off.needsReauth && !off.showsProblemIndicator)
}

@Test @MainActor func remoteAccessLeftOnIsRestoredWhateverTheLegacyLaunchSetting() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    func attempts(_ name: String, active: Bool, extra: [String: Any]) async throws -> Int {
        var count = 0
        let host = try problemHost(folder.appendingPathComponent(name), active: active, extra: extra) { _, _ in
            count += 1
            return try storedClient(nil)
        }
        await host.restoreOnLaunch(model: model)
        return count
    }
    #expect(try await attempts("on", active: true, extra: ["autoEnable": false]) == 1)
    #expect(try await attempts("off", active: false, extra: ["autoEnable": true]) == 0)
    #expect(try await attempts("unconfigured", active: true, extra: ["autoEnable": true, "url": "", "key": ""]) == 0)
}

@Test @MainActor func remoteFailureLogSummaryCarriesOnlyCodesAndTypes() {
    let secret = "owner@example.invalid https://example.invalid"
    #expect(MobileRemoteHost.logSummary(RemoteFailure.signedOut) == "RemoteFailure.signedOut")
    #expect(MobileRemoteHost.logSummary(RemoteFailure.request(503)) == "RemoteFailure.request(503)")
    #expect(MobileRemoteHost.logSummary(RemoteFailure.keychain(-25293)) == "RemoteFailure.keychain(-25293)")
    #expect(MobileRemoteHost.logSummary(URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: secret])) == "URLError -1001")
    #expect(MobileRemoteHost.logSummary(NSError(domain: secret, code: 1, userInfo: [NSLocalizedDescriptionKey: secret])) == "NSError")
}

@Test @MainActor func remoteSnapshotPublishesAccountLimitsOnceOnFirstSharedProject() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let first = Project(path: folder.appendingPathComponent("One").path)
    let second = Project(path: folder.appendingPathComponent("Two").path)
    model.state.projects = [first, second]
    let shared: Set<String> = [first.id.uuidString, second.id.uuidString]

    let fetched = Date(timeIntervalSince1970: 1_767_000_000)
    let resets = Date(timeIntervalSince1970: 1_767_018_000)
    let codexID = try #require(model.agentIDs.first(where: { $0.agent == .codex }))
    model.agentStates[codexID]?.connected = true
    model.agentStates[codexID]?.authenticated = true
    model.agentStates[codexID]?.limits = AccountLimits(
        buckets: [LimitBucket(id: "codex", name: "Codex", windows: [
            LimitWindow(id: "primary", remainingPercent: 77, durationMinutes: 300, resetsAt: resets)
        ])],
        ordinaryUsageAllowed: true,
        fetchedAt: fetched
    )

    let snapshot = await model.remoteSnapshot(projects: shared, useCache: false)
    #expect(snapshot.projects.count == 2)
    let limits = try #require(snapshot.projects[0].accountLimits)
    #expect(snapshot.projects[1].accountLimits == nil)
    #expect(limits.canRefresh == true)
    let codex = try #require(limits.providers.first(where: { $0.id == RemoteModelOption.codexAgent }))
    #expect(codex.connected && codex.authenticated)
    #expect(codex.ordinaryUsageAllowed == true)
    #expect(codex.fetchedAt != nil)
    #expect(codex.buckets.count == 1)
    #expect(codex.buckets[0].windows.first?.remainingPercent == 77)
    #expect(codex.buckets[0].windows.first?.durationMinutes == 300)
    #expect(codex.buckets[0].windows.first?.resetsAt != nil)
}

@Test @MainActor func remoteControlValidatesAndAcceptsAccountLimitsRefresh() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: folder.appendingPathComponent("One").path)
    model.state.projects = [project]

    func makeCommand(chat: String, input: String? = nil) throws -> RemoteCommand {
        let data = try JSONEncoder().encode(RemoteControl(action: RemoteControl.refreshAccountLimits, input: input))
        return RemoteCommand(
            owner: UUID().uuidString.lowercased(),
            device: UUID().uuidString.lowercased(),
            project: project.id.uuidString,
            chat: chat,
            kind: RemoteCommand.controlKind,
            text: String(decoding: data, as: UTF8.self)
        )
    }

    // Valid refresh-all command succeeds
    let allStatus = try await model.executeRemote(makeCommand(chat: RemoteControl.accountLimitsChatPrefix + RemoteControl.allAccountLimits))
    #expect(allStatus == "submitted")

    // Valid single-provider refresh succeeds
    let codexStatus = try await model.executeRemote(makeCommand(chat: RemoteControl.accountLimitsChatPrefix + "codex", input: "codex"))
    #expect(codexStatus == "submitted")

    // Mismatched chat column or unknown provider fails closed
    await #expect(throws: RemoteFailure.self) {
        _ = try await model.executeRemote(makeCommand(chat: RemoteControl.accountLimitsChatPrefix + "all", input: "codex"))
    }
    await #expect(throws: RemoteFailure.self) {
        _ = try await model.executeRemote(makeCommand(chat: RemoteControl.accountLimitsChatPrefix + "unknown", input: "unknown"))
    }
}

@Test(.tags(.critical)) @MainActor func remoteQueueControlsAndMissingWorktreeWorkOffline() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: folder.path), owner = UUID().uuidString.lowercased(), device = UUID().uuidString.lowercased(), id = project.id.uuidString
    model.state.projects = [project]
    model.state.chats = ["a", "b"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.state.queuedMessages = ["a", "b"].map { QueuedMessage(id: "local-user:" + $0, threadID: $0, projectID: project.id, text: "Queued " + $0, model: "", effort: "") }
    model.pauseQueue("a", owner: .user)
    func snapshot(_ chat: String) async throws -> RemoteChat {
        try #require(await model.remoteSnapshot(projects: [id]).chats.first { $0.id == chat })
    }

    let paused = try await snapshot("a")
    #expect(paused.queueWaitReasonCode == "queuePaused" && paused.queueWaitingSince != nil && paused.worktreeMissing == nil)
    // Without its agent only a chat whose folder is gone is archived, and the chat column must name the same chat.
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.archiveChat(owner: owner, device: device, project: id, chat: "a")) }
    var foreign = try RemoteCommand.clearQueue(owner: owner, device: device, project: id, chat: "a")
    foreign.chat = RemoteControl.queueClearChatPrefix + "b"
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(foreign) }
    #expect(try await model.executeRemote(.clearQueue(owner: owner, device: device, project: id, chat: "a")) == "submitted")
    #expect(model.queuedMessages.map(\.threadID) == ["b"])

    model.state.chats[1].worktree = ChatWorktree(path: folder.appendingPathComponent("gone").path, branch: nil)
    let send = RemoteCommand(owner: owner, device: device, project: id, chat: "b", kind: "send", text: "Look at /Users/someone/secret/a.png")
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(send) }
    #expect(model.queuedMessages.isEmpty && model.worktreeMissingClearedText["b"] == "Queued b\n\n" + send.text)
    let missing = try await snapshot("b")
    #expect(missing.worktreeMissing == true && missing.queueWaitReasonCode == "worktreeMissing" && missing.canQueue == false && missing.canInterrupt == false)
    #expect(missing.worktreeMissingText == "Queued b\n\nLook at …/a.png")
    #expect(WorkspaceModel.remoteUnsentText(String(repeating: "x", count: 5000)).count == RemoteChat.worktreeMissingTextLimit)
    #expect(!WorkspaceModel.remoteUnsentText("In " + Locations.root.path + "/remote-inbox/1").contains(Locations.root.path))
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.retryQueue(owner: owner, device: device, project: id, chat: "b")) }
    #expect(try await model.executeRemote(.archiveChat(owner: owner, device: device, project: id, chat: "b")) == "submitted")
    #expect(model.isArchived("b"))
}

@Test @MainActor func remoteProjectNamesTheRolesAReadyAgentRefuses() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-roles-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func projects(requires: Set<AgentRoleRequirement>, connect: Bool = true) async throws -> RemoteProject {
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let stub = CompactionStubAgent(connection: profile.connection, capabilities: [.interactiveSessions, .modelDiscovery],
                                       models: [AgentModelInfo(id: "m", displayName: "M", isDefault: true, defaultEffort: "", efforts: [])],
                                       permissions: AgentPermissionSupport(roleProfiles: true, requires: requires))
        let home = folder.appendingPathComponent(UUID().uuidString)
        let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: stub, home: home, generationHome: home, generationExecutable: nil)],
                                   store: AppStore(file: home.appendingPathComponent("state.sqlite")),
                                   capabilityLedger: CapabilityLedger(file: home.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: home, jobStore: JobStore(file: home.appendingPathComponent("jobs.json")))
        let project = Project(path: folder.path)
        model.state.projects = [project]
        if connect { await model.connect(profile.connection) }
        return try #require(await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false).projects.first)
    }
    let refusing = try await projects(requires: [.shell, .network])
    let refusals = try #require(refusing.roleRefusals?[RemoteModelOption.antigravityAgent])
    #expect(refusals[AgentRoleID.editor] == ["shell", "network"])
    #expect(refusals[AgentRoleID.developer] == nil)
    #expect(try JSONDecoder().decode(RemoteProject.self, from: JSONEncoder().encode(refusing)) == refusing)
    #expect(try await projects(requires: []).roleRefusals == nil)
    #expect(try await projects(requires: [.shell, .network], connect: false).roleRefusals == nil)
}

@Test @MainActor func repeatedSnapshotsFollowChangedRolesAndRoutineChats() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-reuse-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = nil
    let stub = CompactionStubAgent(connection: profile.connection, capabilities: [.interactiveSessions, .modelDiscovery],
                                   models: [AgentModelInfo(id: "m", displayName: "M", isDefault: true, defaultEffort: "", efforts: [])],
                                   permissions: AgentPermissionSupport(roleProfiles: true, requires: [.shell]))
    let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: stub, home: folder, generationHome: folder, generationExecutable: nil)],
                               store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                               capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: folder, jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path), job = UUID(), other = UUID()
    model.state.projects = [project]
    await model.connect(profile.connection)
    func refusals() async throws -> [String: [String]] {
        let shared = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).projects.first)
        return try #require(shared.roleRefusals?[RemoteModelOption.antigravityAgent])
    }
    let first = try await refusals()
    #expect(try await refusals() == first && first[AgentRoleID.editor] == ["shell"] && first["quiet"] == nil)
    var quiet = AgentRoleCatalog.preset(AgentRoleID.editor)
    quiet.id = "quiet"
    model.state.roles = AgentRoleCatalog(custom: [quiet])
    #expect(try await refusals()["quiet"] == ["shell"])

    func chat(_ id: String, _ updated: TimeInterval, job: UUID) -> Chat {
        var chat = Chat(id: id, projectID: project.id, title: id, model: "m")
        chat.scheduledJobID = job; chat.archived = true; chat.updated = Date(timeIntervalSince1970: updated)
        return chat
    }
    model.state.chats = [chat("old", 1, job: job), chat("new", 3, job: job), chat("middle", 2, job: job), chat("foreign", 9, job: other)]
    #expect(model.latestRunChat(of: job)?.id == "new" && model.latestRunChat(of: other)?.id == "foreign" && model.latestRunChat(of: UUID()) == nil)
    model.state.chats.insert(chat("newest", 4, job: job), at: 0)
    #expect(model.latestRunChat(of: job)?.id == "newest" && model.latestRunChat(of: other)?.id == "foreign")
    model.state.chats.removeAll { $0.scheduledJobID == job }
    #expect(model.latestRunChat(of: job) == nil && model.latestRunChat(of: other)?.id == "foreign")
}

/// Idle chats of one connected agent, for the chat menu and the Archive page of the web client.
@MainActor private struct RemoteChatMenuFixture {
    let folder: URL, model: WorkspaceModel, agent: CompactionStubAgent, project: Project
    let owner = UUID().uuidString.lowercased(), device = UUID().uuidString.lowercased()
    var id: String { project.id.uuidString }

    init(_ chats: [String]) async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-menu-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = CompactionStubAgent(connection: profile.connection, capabilities: [.interactiveSessions, .modelDiscovery],
                                    models: [AgentModelInfo(id: "m", displayName: "M", isDefault: true, defaultEffort: "", efforts: [])])
        let home = folder.appendingPathComponent("agy")
        model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
                               store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                               capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: folder.appendingPathComponent("codex"),
                               jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
        project = Project(path: folder.path)
        model.state.projects = [project]
        model.projectID = project.id
        model.state.chats = chats.map { name in
            var chat = Chat(session: AgentSessionReference(connection: profile.connection, nativeID: "native-" + name), projectID: project.id, title: name, model: "m")
            chat.id = name
            return chat
        }
        await model.connect(profile.connection)
        try await model.store.save(model.state)
    }
    func update(_ chat: String, _ change: (inout Chat) -> Void) {
        if let index = model.chatIndex(chat) { change(&model.state.chats[index]) }
    }
    func archive(_ chat: String) async throws -> String {
        try await model.executeRemote(.archiveChat(owner: owner, device: device, project: id, chat: chat))
    }
    func delete(_ chat: String, confirmed: Bool = true) throws -> RemoteCommand {
        try .deleteChat(owner: owner, device: device, project: id, chat: chat, confirmed: confirmed)
    }
    func dismiss(_ chat: String, resolved: Bool) async throws -> String {
        try await model.executeRemote(.dismissChatWaiting(owner: owner, device: device, project: id, chat: chat, resolved: resolved))
    }
    func close() async {
        await model.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }
}
private func isInvalid(_ error: any Error) -> Bool { if case RemoteFailure.invalidCommand = error { true } else { false } }
private func isUncertain(_ error: any Error) -> Bool { if case RemoteFailure.uncertain = error { true } else { false } }

@Test(.tags(.critical)) @MainActor func remoteArchiveTakesIdleChatsAndRefusesWorkingOnes() async throws {
    let fixture = try await RemoteChatMenuFixture(["idle", "busy", "background", "coordinator", "lost"])
    let model = fixture.model
    model.runs["busy"] = { var run = ChatRunState(); run.running = true; run.turnID = "t"; return run }()
    model.activity.replaceBackgroundWaits(["background": 1])
    fixture.update("coordinator") { $0.coordinator = true }

    let chats = Dictionary(uniqueKeysWithValues: await model.remoteSnapshot(projects: [fixture.id]).chats.map { ($0.id, $0) })
    #expect(chats["idle"]?.canArchive == true && chats["idle"]?.canDelete == true && chats["idle"]?.archiveBlockReason == nil)
    #expect(chats["busy"]?.canArchive == false && chats["busy"]?.canDelete == false)
    #expect(chats["background"]?.canArchive == false && chats["background"]?.archiveBlockReason != nil && chats["background"]?.canDelete == false)
    #expect(chats["coordinator"]?.canArchive == nil && chats["coordinator"]?.canDelete == nil)

    for chat in ["busy", "background", "coordinator"] {
        await #expect { _ = try await fixture.archive(chat) } throws: { isInvalid($0) }
        #expect(!model.isArchived(chat))
    }
    #expect(await fixture.agent.archiveCalls.isEmpty)
    model.chatID = "idle"
    #expect(try await fixture.archive("idle") == "submitted")
    #expect(model.isArchived("idle") && model.chatID == nil && !model.showingArchive)

    await fixture.agent.loseAnswers(true)
    await #expect { _ = try await fixture.archive("lost") } throws: { isUncertain($0) }
    #expect(!model.isArchived("lost"))
    await fixture.close()
}

@Test(.tags(.critical)) @MainActor func remoteDeleteNeedsConfirmationAndNeverRepeatsAnUncertainOne() async throws {
    let fixture = try await RemoteChatMenuFixture(["active", "archived", "busy", "background", "lost"])
    let model = fixture.model
    fixture.update("archived") { $0.archived = true }
    model.runs["busy"] = { var run = ChatRunState(); run.running = true; run.turnID = "t"; return run }()
    model.activity.replaceBackgroundWaits(["background": 1])

    await #expect { _ = try await model.executeRemote(fixture.delete("active", confirmed: false)) } throws: { isInvalid($0) }
    var foreign = try fixture.delete("active")
    foreign.chat = RemoteControl.deleteChatPrefix + "archived"
    await #expect { _ = try await model.executeRemote(foreign) } throws: { isInvalid($0) }
    for chat in ["busy", "background"] {
        await #expect { _ = try await model.executeRemote(fixture.delete(chat)) } throws: { isInvalid($0) }
    }
    #expect(await fixture.agent.deleteCalls.isEmpty && model.state.chats.count == 5)

    #expect(try await model.executeRemote(fixture.delete("active")) == "submitted")
    #expect(try await model.executeRemote(fixture.delete("archived")) == "submitted")
    #expect(try await model.store.load().chats.map(\.id) == ["busy", "background", "lost"])

    await fixture.agent.loseAnswers(true)
    let command = try fixture.delete("lost"), journal = RemoteJournal(file: fixture.folder.appendingPathComponent("journal.json"))
    try await journal.begin(command)
    await #expect { _ = try await model.executeRemote(command) } throws: { isUncertain($0) }
    await #expect(throws: RemoteFailure.self) { try await journal.begin(command) }
    #expect(model.hasChat("lost") && model.runs["lost"]?.queuePaused == true)
    #expect(await fixture.agent.deleteCalls.map(\.nativeID) == ["native-active", "native-archived", "native-lost"])
    await fixture.close()
}

@Test @MainActor func remoteDismissSettlesQuestionsAndImportantMessages() async throws {
    let fixture = try await RemoteChatMenuFixture(["resolved", "irrelevant", "important"])
    let model = fixture.model
    for chat in ["resolved", "irrelevant"] {
        fixture.update(chat) { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") }
        #expect(try await fixture.dismiss(chat, resolved: chat == "resolved") == "submitted")
        #expect(model.chat(chat)?.currentTurnCheck?.waits == false)
    }
    #expect(model.chat("resolved")?.resolvedQuestion == "Which one?" && model.chat("irrelevant")?.resolvedQuestion == nil)

    let item = AttentionItem(kind: .blocker, text: "Renew the token", jobID: nil, jobName: "Nightly", runID: nil, threadID: "important", now: Date())
    model.attention = try await model.attentionStore.update { $0.items = [item] }.0
    #expect(model.chatState(try #require(model.chat("important")), model.chatStateContext()) == .waiting(.important))
    await #expect { _ = try await fixture.dismiss("important", resolved: false) } throws: { isInvalid($0) }
    #expect(model.overviewAttention.count == 1)
    #expect(try await fixture.dismiss("important", resolved: true) == "submitted")
    #expect(model.overviewAttention.isEmpty)
    await fixture.close()
}

@Test(.tags(.critical)) @MainActor func remoteSendRestoresAnArchivedChatBeforeDelivery() async throws {
    let fixture = try await RemoteChatMenuFixture(["archived", "search", "gone", "lost", "open"])
    let model = fixture.model
    for chat in ["archived", "search", "gone", "lost"] { fixture.update(chat) { $0.archived = true } }
    fixture.update("search") { $0.chatSearch = true }
    fixture.update("gone") { $0.worktree = ChatWorktree(path: fixture.folder.appendingPathComponent("gone").path, branch: nil) }
    model.chatID = "open"
    func send(_ chat: String) async throws -> String {
        try await model.executeRemote(RemoteCommand(owner: fixture.owner, device: fixture.device, project: fixture.id, chat: chat, kind: "send", text: "Go on"))
    }
    for chat in ["search", "gone"] {
        await #expect { _ = try await send(chat) } throws: { isInvalid($0) }
        #expect(model.isArchived(chat))
    }
    #expect(await fixture.agent.archiveCalls.isEmpty)

    #expect(try await send("archived") == "submitted")
    #expect(!model.isArchived("archived") && model.chat("archived")?.webSince != nil && model.chatID == "open")
    #expect(await fixture.agent.archiveCalls == [false])
    #expect(await fixture.agent.submittedPrompts.count == 1)

    // The agent did not confirm the restore, so nothing is sent.
    await fixture.agent.loseAnswers(true)
    await #expect { _ = try await send("lost") } throws: { isInvalid($0) }
    #expect(await fixture.agent.submittedPrompts.count == 1)
    #expect(model.isArchived("lost"))
    await fixture.close()
}

@Test @MainActor func remoteArchivePageListsSearchesAndReadsWithoutRestoring() async throws {
    let fixture = try await RemoteChatMenuFixture(["Budget", "Holiday", "Active", "Audit", "Foreign"])
    let model = fixture.model, other = Project(path: "/tmp/other-archive")
    model.state.projects.append(other)
    let now = Date()
    for (index, chat) in ["Budget", "Holiday", "Audit", "Foreign"].enumerated() {
        fixture.update(chat) { $0.archived = true; $0.updated = now.addingTimeInterval(-Double(index) * 60) }
    }
    fixture.update("Audit") { $0.autonomyRoleKind = .wakeupAudit }
    fixture.update("Foreign") { $0.projectID = other.id }
    let holiday = try #require(model.chat("Holiday"))
    try await model.store.saveTranscript(AgentTranscriptSnapshot(
        conversation: ConversationID(holiday.id), source: holiday.nativeSession!, revision: "r0", capturedAt: now, completeness: .complete,
        items: [AgentTranscriptItem(id: "u", kind: .user, text: "Find a lighthouse"), AgentTranscriptItem(id: "a", kind: .assistant, text: "Found it")]))
    let infos = model.chatSearchInfos(), blobs = try await model.store.transcriptBlobs(conversationIDs: infos.map(\.id))
    try await model.chatSearchIndex.index(infos.map { ($0, blobs[$0.id]) })

    let both: Set<String> = [fixture.id, other.id.uuidString], phone = UUID().uuidString
    func list(_ fields: [String: String], projects: Set<String>) async throws -> RemoteArchiveList? {
        guard let answer = await MobileRemoteHost.archiveAnswer(fields.merging(["kind": "archive_list"]) { $1 }, phone: phone, model: model, projects: projects) else { return nil }
        return try JSONDecoder().decode(RemoteArchiveList.self, from: Data(try #require(answer["data"]).utf8))
    }
    #expect(try await list([:], projects: both)?.chats.map(\.id) == ["Budget", "Holiday", "Foreign"])
    #expect(try await list(["project": other.id.uuidString], projects: both)?.chats.map(\.id) == ["Foreign"])
    #expect(try await list(["offset": "2"], projects: both)?.chats.map(\.id) == ["Foreign"])
    #expect(try await list(["project": other.id.uuidString], projects: [fixture.id]) == nil)
    #expect(try await list([:], projects: [fixture.id])?.total == 2)
    #expect(try await list(["query": "budg"], projects: both)?.chats.map(\.id) == ["Budget"])
    let found = try #require(try await list(["query": "lighthouse"], projects: both)?.chats.first)
    #expect(found.id == "Holiday" && found.snippet?.contains("lighthouse") == true && found.canSend && found.canDelete)

    func read(_ chat: String, before: String = "", projects: Set<String>) async throws -> RemoteArchiveChatDetail {
        let answer = await MobileRemoteHost.archiveAnswer(["kind": "archive_chat", "chat": chat, "before": before], phone: phone, model: model, projects: projects)
        return try JSONDecoder().decode(RemoteArchiveChatDetail.self, from: Data(try #require(answer?["data"]).utf8))
    }
    let detail = try await read("Holiday", projects: both)
    #expect(detail.messages.map(\.text) == ["Find a lighthouse", "Found it"] && detail.before == nil && detail.chat?.canSend == true)
    #expect(try await read("Holiday", before: "a", projects: both).messages.map(\.id) == ["u"])
    #expect(try await read("Foreign", projects: [fixture.id]).notFound == true)
    #expect(try await read("Active", projects: both).notFound == true)
    #expect(model.isArchived("Holiday") && model.chatID == nil)
    #expect(await fixture.agent.archiveCalls.isEmpty)
    await fixture.close()
}

@Test(.tags(.critical)) @MainActor func remoteChatHistoryServesOnlySharedChatsFromMemoryAndStore() async throws {
    let fixture = try await RemoteChatMenuFixture(["Open", "Stored", "Audit", "Foreign", "Archived"])
    let model = fixture.model, other = Project(path: "/tmp/other-history")
    model.state.projects.append(other)
    fixture.update("Audit") { $0.autonomyRoleKind = .wakeupAudit; $0.webSince = Date() }
    fixture.update("Foreign") { $0.projectID = other.id }
    fixture.update("Archived") { $0.archived = true }
    let started = Date(timeIntervalSince1970: 1_800_000_000)
    func items(_ name: String) -> [TranscriptItem] {
        var user = TranscriptItem(id: name + "-u", kind: "user", text: "Ask " + name); user.turnID = "t"
        var thinking = TranscriptItem(id: name + "-k", kind: "thinking", text: "Thoughts of " + name); thinking.seconds = 4
        let call = TranscriptItem(id: name + "-c", kind: "activity", text: "Bash\n{\"command\":\"echo \(name)\"}")
        var result = TranscriptItem(id: name + "-c:result", kind: "activity", text: name); result.exitCode = 0
        var answer = TranscriptItem(id: name + "-a", kind: "assistant", text: "Answer " + name,
                                    timing: ResponseTiming(startedAt: started, completedAt: started.addingTimeInterval(75)))
        answer.turnID = "t"
        return [user, thinking, call, result, answer]
    }
    for name in ["Open", "Stored", "Audit", "Foreign", "Archived"] {
        let chat = try #require(model.chat(name))
        try await model.store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: try #require(chat.nativeSession), items: items(name)))
    }
    model.chatID = "Open"; model.items = items("Open")

    let shared: Set<String> = [fixture.id]
    func history(_ chat: String, before: String = "") async throws -> RemoteChatHistoryPage {
        let answer = await MobileRemoteHost.chatHistoryAnswer(["chat": chat, "before": before], model: model, projects: shared)
        #expect(answer?["chat"] == chat)
        return try JSONDecoder().decode(RemoteChatHistoryPage.self, from: Data(try #require(answer?["data"]).utf8))
    }
    func detail(_ chat: String, _ fields: [String: String]) async throws -> RemoteTurnDetail? {
        guard let answer = await MobileRemoteHost.turnDetailAnswer(fields.merging(["chat": chat]) { $1 }, model: model, projects: shared) else { return nil }
        return try JSONDecoder().decode(RemoteTurnDetail.self, from: Data(try #require(answer["data"]).utf8))
    }
    let format = WorkspaceModel.remoteTimestampFormatter
    for name in ["Open", "Stored", "Archived"] {
        let page = try await history(name)
        #expect(page.messages.map(\.id) == [name + "-u", name + "-a"] && page.total == 2 && page.before == nil)
        #expect(page.messages.map(\.at) == [format.string(from: started), format.string(from: started.addingTimeInterval(75))])
        #expect(page.messages.map(\.duration) == [nil, 75])
        #expect(page.turnSummaries == [RemoteTurnSummary(id: name + "-a", actions: 1, thinking: true, thinkingSeconds: 4)])
        #expect(try await history(name, before: name + "-a").messages.map(\.id) == [name + "-u"])
        #expect(try await detail(name, ["turn": name + "-a", "section": "thinking"])?.text == "Thoughts of " + name)
        #expect(try await detail(name, ["turn": name + "-a", "section": "step", "step": name + "-c"])?.text == name)
        // Another chat's turn is not found here.
        #expect(try await detail(name, ["turn": "Foreign-a", "section": "thinking"])?.notFound == true)
    }
    for name in ["Audit", "Foreign", "Unknown"] {
        #expect(try await history(name) == RemoteChatHistoryPage(notFound: true))
        for section in ["thinking", "actions", "step", "plan"] {
            #expect(try await detail(name, ["turn": name + "-a", "section": section, "step": name + "-c"]) == RemoteTurnDetail(notFound: true))
        }
    }
    let valid = ["turn": "Open-a", "section": "actions"]
    #expect(try await detail("Open", valid)?.totalSteps == 1)
    for broken in [["section": "diff"], ["offset": "-1"], ["offset": "x"], ["turn": ""], ["section": "step"], ["turn": String(repeating: "t", count: 501)]] {
        #expect(try await detail("Open", valid.merging(broken) { $1 }) == nil)
    }
    #expect(await MobileRemoteHost.chatHistoryAnswer(["chat": ""], model: model, projects: shared) == nil)

    let archived = await model.remoteArchiveChatDetail("Archived", projects: shared, before: nil)
    #expect(archived.messages.map(\.at) == [format.string(from: started), format.string(from: started.addingTimeInterval(75))])
    #expect(archived.messages.last?.duration == 75)
    // A chat that is not open publishes the same fields as the open one, also when its transcript is not cached.
    await model.store.flushTranscripts()
    await model.store.releaseCachedTranscripts(keeping: nil)
    let snapshot = await model.remoteSnapshot(projects: shared, useCache: false)
    for name in ["Open", "Stored"] {
        let chat = try #require(snapshot.chats.first { $0.id == name })
        #expect(chat.totalMessages == 2 && chat.messages.last?.duration == 75 && chat.messages.allSatisfy { $0.at != nil })
        #expect(chat.turnSummaries == [RemoteTurnSummary(id: name + "-a", actions: 1, thinking: true, thinkingSeconds: 4)])
    }
    let audit = try #require(snapshot.chats.first { $0.id == "Audit" })
    #expect(audit.totalMessages == nil && audit.turnSummaries == nil)
    await fixture.close()
}

@Test @MainActor func remoteTurnSummariesAddLittleToTheSnapshotOfALongChat() async throws {
    let model = WorkspaceModel(), project = Project(path: "/tmp/long-chat")
    model.state.projects = [project]
    model.state.chats = [Chat(id: "long", projectID: project.id, title: "Long", model: "")]
    model.chatID = "long"
    let started = Date(timeIntervalSince1970: 1_800_000_000)
    model.items = (0..<50).flatMap { turn -> [TranscriptItem] in
        var thinking = TranscriptItem(id: UUID().uuidString, kind: "thinking", text: String(repeating: "Consider the options. ", count: 100))
        thinking.seconds = 12
        let actions = (0..<8).flatMap { _ -> [TranscriptItem] in
            let id = UUID().uuidString
            return [TranscriptItem(id: id, kind: "activity", text: "Bash\n{\"command\":\"swift build\"}"),
                    TranscriptItem(id: ActivityDetail.resultID(of: id), kind: "activity", text: String(repeating: "Compiling module\n", count: 100))]
        }
        let plan = AgentPlan(entries: (0..<5).map { .init(content: "Step \($0)", status: $0 < 3 ? .completed : .pending) })
        let at = started.addingTimeInterval(Double(turn) * 600)
        return [TranscriptItem(id: UUID().uuidString, kind: "user", text: String(repeating: "Question \(turn). ", count: 20)), thinking] + actions
            + [plan.transcriptItem(turn: "t\(turn)"),
               TranscriptItem(id: UUID().uuidString, kind: "assistant", text: String(repeating: "Answer \(turn). ", count: 60),
                              timing: ResponseTiming(startedAt: at, completedAt: at.addingTimeInterval(90)))]
    }
    let after = try #require(await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false).chats.first)
    #expect(after.totalMessages == 100 && after.messages.count == 20 && after.turnSummaries?.count == 10)
    #expect(after.turnSummaries?.allSatisfy { $0.actions == 8 && $0.thinkingSeconds == 12 && $0.planDone == 3 && $0.planTotal == 5 } == true)
    var before = after
    before.totalMessages = nil; before.turnSummaries = nil
    let sizes = (before: try JSONEncoder().encode(before).count, after: try JSONEncoder().encode(after).count)
    print("RemoteChat JSON, 100 messages: \(sizes.before) bytes before, \(sizes.after) bytes after, +\(sizes.after - sizes.before)")
    #expect(sizes.after - sizes.before < 2_000)
}

@Test @MainActor func remoteProjectChatsPageListsTheWholeSidebarOfOneProject() async throws {
    let model = WorkspaceModel()
    let missing = Project(path: "/tmp/missing-" + UUID().uuidString), other = Project(path: FileManager.default.temporaryDirectory.path)
    model.state.projects = [missing, other]
    let now = Date()
    var chats = (0..<70).map { index in
        var chat = Chat(id: "chat-\(String(format: "%02d", index))", projectID: missing.id, title: "Chat \(index)", model: "")
        chat.updated = now.addingTimeInterval(-Double(index / 2) * 60) // Pairs share a time, so the ID decides.
        if index >= 60 { chat.sidebarOrder = 70 - index }
        return chat
    }
    chats[3].limitResume = LimitResume(resetsAt: nil, continueAt: now)
    var archived = Chat(id: "archived", projectID: missing.id, title: "Archived", model: ""); archived.archived = true
    var audit = Chat(id: "audit", projectID: missing.id, title: "Audit", model: ""); audit.autonomyRoleKind = .wakeupAudit
    var restored = Chat(id: "restored", projectID: other.id, title: "Restored", model: "")
    restored.updated = now.addingTimeInterval(-90 * 24 * 3600); restored.webSince = now
    model.state.chats = chats.reversed() + [archived, audit, restored]
    model.restartWaitingChatIDs = ["chat-04"]

    let shared = model.state.remoteProjectIDs
    let snapshot = await model.remoteSnapshot(projects: shared, useCache: false)
    #expect(snapshot.projects.map(\.chatCount) == [70, 1] && snapshot.projects.map(\.folderMissing) == [true, nil])
    #expect(snapshot.projects.allSatisfy { $0.git == nil })
    #expect(snapshot.chats.contains { $0.id == "restored" })
    #expect(snapshot.chats.first { $0.id == "chat-03" }?.limitContinueAt == WorkspaceModel.remoteTimestampFormatter.string(from: now))
    #expect(snapshot.chats.filter { $0.restartWaiting != nil }.map(\.id) == ["chat-04"])

    func page(_ fields: [String: String], projects: Set<String>) throws -> RemoteProjectChatsPage? {
        guard let answer = MobileRemoteHost.projectChatsAnswer(fields, model: model, projects: projects) else { return nil }
        return try JSONDecoder().decode(RemoteProjectChatsPage.self, from: Data(try #require(answer["data"]).utf8))
    }
    let id = missing.id.uuidString
    let first = try #require(try page(["project": id], projects: shared))
    let next = try #require(first.nextOffset)
    let second = try #require(try page(["project": id.lowercased(), "offset": String(next)], projects: shared))
    #expect((first.chats + second.chats).map(\.id) == chats.prefix(60).map(\.id) + chats.suffix(10).reversed().map(\.id))
    #expect(first.total == 70 && second.nextOffset == nil)
    #expect(first.chats[3].limitContinueAt != nil && first.chats[4].restartWaiting == true && first.chats[5].restartWaiting == nil)
    #expect(try page(["project": id, "offset": "500"], projects: shared)?.chats.isEmpty == true)
    #expect(try page(["project": id, "offset": "-1"], projects: shared) == nil)
    #expect(try page(["project": id, "offset": "x"], projects: shared) == nil)
    #expect(try page(["project": id], projects: [other.id.uuidString]) == nil)
    #expect(try page([:], projects: shared) == nil)
}

@Test @MainActor func remoteSnapshotPublishesRestartInterruptedTimestamp() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    let project = Project(path: folder.path)
    let now = Date(), restartedAt = now.addingTimeInterval(-120), workerNow = now.addingTimeInterval(-30)
    func chat(_ id: String) -> Chat {
        var chat = Chat(id: id, projectID: project.id, title: id, model: "")
        chat.updated = now.addingTimeInterval(-3600)
        return chat
    }
    var turn = chat("turn"), marked = chat("marked"), archived = chat("archived"), worker = chat("worker"), stopped = chat("stopped")
    turn.turnInFlightID = "t1"; archived.turnInFlightID = "t2"; archived.archived = true
    marked.turnInFlightID = "t3"; marked.restartInterruptedAt = now.addingTimeInterval(-9000)
    func workerState() -> CodingWorkerState {
        CodingWorkerState(id: "cw-" + UUID().uuidString.lowercased(), goal: "Refactor", model: "claude-opus-5-6", effort: "medium",
                          maxTurns: 25, timeoutSeconds: 1200, activity: "Starting")
    }
    worker.codingWorker = workerState(); stopped.codingWorker = workerState()
    stopped.codingWorker?.markStoppedByUser()
    model.state.projects = [project]
    model.state.chats = [turn, marked, archived, worker, stopped, chat("idle")]

    let intentURL = folder.appendingPathComponent("intent.json")
    try PlannedRestartIntent(kind: .plannedRestart, recordedAt: restartedAt, activeAutoAdvancePlanIDs: []).save(to: intentURL)
    model.recoverHandoffPlansForBoot(continuationURL: folder.appendingPathComponent("none.json"), intentURL: intentURL, now: now)
    model.normalizeInterruptedCodingWorkers(inboxRoot: folder.appendingPathComponent("inbox"), now: workerNow)
    // A later launch finds both marks and keeps their times.
    model.recoverRestartInterruptedTurnsOnLaunch(now: now.addingTimeInterval(60))
    model.normalizeInterruptedCodingWorkers(inboxRoot: folder.appendingPathComponent("inbox"), now: now.addingTimeInterval(60))
    #expect(model.chat("turn")?.restartInterruptedAt == restartedAt && model.chat("worker")?.restartInterruptedAt == workerNow)
    #expect(model.chat("marked")?.restartInterruptedAt == marked.restartInterruptedAt)
    #expect(["archived", "stopped", "idle"].allSatisfy { model.chat($0)?.restartInterruptedAt == nil })

    // The cache stays on, so each change must reach the published chat.
    func published(_ id: String) async -> String? {
        await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first { $0.id == id }?.restartInterruptedAt
    }
    func listed(_ id: String) -> String? {
        model.remoteProjectChats(projectID: project.id, offset: 0, projects: [project.id.uuidString]).chats.first { $0.id == id }?.restartInterruptedAt
    }
    let turnTime = WorkspaceModel.remoteTimestampFormatter.string(from: restartedAt), workerTime = WorkspaceModel.remoteTimestampFormatter.string(from: workerNow)
    #expect(await published("turn") == turnTime && listed("turn") == turnTime)
    #expect(await published("worker") == workerTime && listed("worker") == workerTime)
    model.runs["turn", default: ChatRunState()].sending = true
    #expect(await published("turn") == nil && listed("turn") == nil)
    model.runs["turn", default: ChatRunState()].sending = false
    #expect(await published("turn") == turnTime)

    for id in ["turn", "worker"] {
        model.runs[id, default: ChatRunState()].running = true
        model.runs[id, default: ChatRunState()].turnID = "next"
        #expect(await published(id) == nil && listed(id) == nil)
        model.finishActiveTurn(threadID: id, turnID: "next", status: .completed, hasError: false)
        #expect(await published(id) == nil && listed(id) == nil)
        #expect(model.chat(id)?.restartInterruptedAt == nil && model.chat(id)?.codingWorker?.interruptedByRestart == nil)
    }
    // Without an intent the app crashed: the launch is the closest known time.
    model.state.chats[0].turnInFlightID = "t4"
    model.recoverRestartInterruptedTurnsOnLaunch(now: now)
    #expect(model.chat("turn")?.restartInterruptedAt == now)
}

@Test @MainActor func remoteProjectHiddenTogglesTheSidebarAndLeavesTheHiddenProject() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    let project = Project(path: "/tmp/hide-me"), other = Project(path: "/tmp/keep-me")
    model.state.projects = [project, other]
    model.state.chats = [Chat(id: "open", projectID: project.id, title: "Open", model: "")]
    model.projectID = project.id; model.chatID = "open"
    func set(_ hidden: Bool, on model: WorkspaceModel) async throws -> String {
        try await model.executeRemote(.setProjectHidden(owner: "owner", device: "device", project: project.id.uuidString, hidden: hidden))
    }
    #expect(try await set(true, on: model) == "submitted")
    #expect(model.state.hiddenProjects.map(\.id) == [project.id] && model.projectID == other.id && model.chatID == nil)
    #expect(try await model.store.load().projects.first { $0.id == project.id }?.isHidden == true)
    #expect(try await set(true, on: model) == "submitted")
    #expect(try await set(false, on: model) == "submitted")
    #expect(model.state.hiddenProjects.isEmpty && model.projectID == other.id)
    #expect(try await model.store.load().projects.first { $0.id == project.id }?.isHidden == false)

    model.state.removeProject(project.id)
    await #expect(throws: RemoteFailure.self) { _ = try await set(false, on: model) }
    #expect(model.state.projects.first?.isRemoved == true)

    // The state cannot be saved, so nothing changes.
    let blocker = folder.appendingPathComponent("file")
    try Data().write(to: blocker)
    let broken = WorkspaceModel(store: AppStore(file: blocker.appendingPathComponent("state.sqlite")))
    broken.state.projects = [project, other]; broken.projectID = project.id
    await #expect(throws: (any Error).self) { _ = try await set(true, on: broken) }
    #expect(broken.state.hiddenProjects.isEmpty && broken.projectID == project.id)
}

/// Two shared projects and a removed one, which is not shared, with handoff plans in files.
@MainActor private struct RemotePlanBench {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("remote-plan-\(UUID().uuidString)")
    let model: WorkspaceModel
    let main: Project, second: Project, hidden: Project
    let creator: Chat
    var shared: Set<String> { [main.id.uuidString, second.id.uuidString] }

    init(agents: [AgentRegistration]? = nil) throws {
        for folder in ["plans", "inbox", "Main", "Second", "Private"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let root = root
        func project(_ name: String) -> Project {
            var project = Project(path: root.appendingPathComponent(name).path)
            project.chatRoleID = AgentRoleID.developer
            return project
        }
        main = project("Main"); second = project("Second"); hidden = project("Private")
        creator = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: main.id, title: "Creator", model: "m")
        let store = AppStore(file: root.appendingPathComponent("meta.sqlite")), jobs = JobStore(file: root.appendingPathComponent("jobs.json"))
        if let agents {
            model = WorkspaceModel(agents: agents, store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: jobs)
        } else {
            model = WorkspaceModel(store: store, summaryResources: nil, jobStore: jobs)
        }
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("inbox")
        model.settingsProposalDirectory = root.appendingPathComponent("requests")
        model.state.projects = [main, second, hidden]
        model.state.chats = [creator]
        model.state.removeProject(hidden.id)
    }
    func step(_ title: String, in project: Project? = nil, _ status: HandoffPlanStepStatus = .pending, summary: String? = nil, notes: String? = nil) -> HandoffPlanStep {
        let project = project ?? main
        return HandoffPlanStep(title: title, targetProjectID: project.id, targetProjectName: project.name, prompt: "Do \(title)", status: status,
                               summary: summary, nextStepNotes: notes)
    }
    func add(_ title: String, source: String? = nil, _ steps: [HandoffPlanStep]) throws -> HandoffPlan {
        let plan = HandoffPlan(sourceChatID: source ?? creator.id, title: title, steps: steps), encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        model.refreshHandoffPlans()
        return plan
    }
    func act(_ action: String, _ step: HandoffPlanStep, of plan: HandoffPlan, project: String? = nil) async throws -> String {
        try await model.executeRemote(.handoffPlanStepAction(owner: "o", device: "d", project: project ?? main.id.uuidString, chat: creator.id,
                                                             payload: .init(planID: plan.id, stepID: step.id, action: action)))
    }
    func close(_ plan: HandoffPlan) async throws -> String {
        try await model.executeRemote(.handoffPlanClose(owner: "o", device: "d", project: main.id.uuidString, chat: creator.id, planID: plan.id))
    }
    func hasCard(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Bool {
        model.handoffProposals.contains { $0.id == HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id) }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func theWebRecoversAndRestoresAPlanStepWithoutLaunchingIt() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let step = bench.step("One", .staged), plan = try bench.add("Plan", [step, bench.step("Two")])
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepLaunchStates[step.id] = .uncertain; $0.autoAdvanceEnabled = true; $0.pausedReason = .uncertainLaunch
    }
    await #expect(throws: RemoteFailure.self) { try await bench.act("reset_uncertain", step, of: plan, project: bench.hidden.id.uuidString) }
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step.id] == .uncertain)
    for _ in 0..<2 {
        #expect(try await bench.act("reset_uncertain", step, of: plan) == "submitted")
        #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step.id] == nil && bench.hasCard(step, of: plan))
        #expect(model.state.chats.map(\.id) == [bench.creator.id] && model.launchingHandoffProposalIDs.isEmpty && model.handoffPlanCountdowns.isEmpty)
    }

    model.dismissHandoffPlanStep(planID: plan.id, stepID: step.id)
    #expect(!bench.hasCard(step, of: plan))
    for _ in 0..<2 {
        #expect(try await bench.act("restore_dismissed", step, of: plan) == "submitted")
        #expect(!model.handoffPlanControl(for: plan.id).dismissedStepIDs.contains(step.id) && bench.hasCard(step, of: plan))
        #expect(model.state.chats.count == 1)
    }
    // A step that already started has no card to bring back.
    model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates[step.id] = .launching }
    for action in ["restore_dismissed", "reset_uncertain", "skip", "unskip"] {
        await #expect(throws: RemoteFailure.self) { try await bench.act(action, step, of: plan) }
    }
}

@Test @MainActor func theWebSkipsAndReturnsOnlyAWaitingStep() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let done = bench.step("Done", .completed), staged = bench.step("Staged", .staged), last = bench.step("Last")
    let plan = try bench.add("Plan", [done, staged, last])
    for _ in 0..<2 {
        #expect(try await bench.act("skip", last, of: plan) == "submitted")
        #expect(model.handoffPlanControl(for: plan.id).skippedStepIDs == [last.id])
    }
    for _ in 0..<2 {
        #expect(try await bench.act("unskip", last, of: plan) == "submitted")
        #expect(model.handoffPlanControl(for: plan.id).skippedStepIDs.isEmpty)
    }
    await #expect(throws: RemoteFailure.self) { try await bench.act("skip", done, of: plan) }
    await #expect(throws: RemoteFailure.self) { try await bench.act("unskip", done, of: plan) }
    await #expect(throws: RemoteFailure.self) { try await bench.act("skip", staged, of: plan) }
    await #expect(throws: RemoteFailure.self) { try await bench.act("skip", bench.step("Unknown"), of: plan) }

    // A plan that has nothing to do with a shared project is out of reach.
    let secret = try bench.add("Secret", source: "gone", [bench.step("Only", in: bench.hidden)])
    await #expect(throws: RemoteFailure.self) { try await bench.act("skip", secret.steps[0], of: secret) }
    #expect(model.handoffPlanControl(for: secret.id).skippedStepIDs.isEmpty)
}

@Test @MainActor func theWebSwitchesThePlanBranchAndPausesAnApprovedPlan() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let plan = try bench.add("Plan", [bench.step("One"), bench.step("Two")]), single = try bench.add("Single", [bench.step("Only")])
    func published(_ plan: HandoffPlan) throws -> RemoteHandoffPlan {
        try #require(model.remoteActivePlans(projects: bench.shared, fallback: nil).values.joined().first { $0.id == plan.id.lowercased() })
    }
    func set(_ policy: String, _ plan: HandoffPlan) async throws -> String {
        try await model.executeRemote(.handoffPlanDeliveryPolicy(owner: "o", device: "d", project: bench.main.id.uuidString, chat: bench.creator.id,
                                                                 payload: .init(planID: plan.id, deliveryPolicy: policy)))
    }
    // Without a verification queue the project cannot deliver a plan's branch.
    #expect(try published(plan).canToggleDeliveryPolicy == nil)
    await #expect(throws: RemoteFailure.self) { try await set("plan_branch", plan) }

    let scripts = URL(fileURLWithPath: bench.main.path).appendingPathComponent("scripts")
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
    try Data().write(to: scripts.appendingPathComponent("verify-project.py"))
    #expect(try published(plan).canToggleDeliveryPolicy == true && published(plan).deliveryPolicy == "per_step")
    #expect(try published(single).canToggleDeliveryPolicy == nil)
    await #expect(throws: RemoteFailure.self) { try await set("plan_branch", single) }

    model.mutateHandoffPlanControl(for: plan.id) { $0.autoAdvanceEnabled = true }
    #expect(try await set("plan_branch", plan) == "submitted")
    #expect(try published(plan).deliveryPolicy == "plan_branch" && model.handoffPlanControl(for: plan.id).pausedReason == .planModified)
    #expect(try await set("per_step", plan) == "submitted")
    #expect(try published(plan).deliveryPolicy == "per_step")
}

@Test @MainActor func theWebTakesAPlanOutOfTheQueueAndClosesIt() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let first = try bench.add("First", [bench.step("A", .staged)]), queued = try bench.add("Queued", [bench.step("B")])
    model.mutateHandoffPlanControl(for: queued.id) {
        $0.queueState = .waiting; $0.queuedAfterPlanID = first.id; $0.queuedForProjectID = bench.main.id; $0.queuedAt = Date()
        $0.autoAdvanceEnabled = true; $0.pausedReason = .queuedWaiting
    }
    func published(_ plan: HandoffPlan) async throws -> RemoteHandoffPlan {
        let snapshot = await model.remoteSnapshot(projects: bench.shared)
        return try #require(snapshot.projects.flatMap { $0.activePlans ?? [] }.first { $0.id == plan.id })
    }
    let waiting = try await published(queued)
    #expect(waiting.queueState == "waiting" && waiting.queuedAfterPlanID == first.id && waiting.queuedAfterPlanTitle == "First" && waiting.canClose == true)
    for _ in 0..<2 {
        #expect(try await model.executeRemote(.handoffPlanDequeue(owner: "o", device: "d", project: bench.main.id.uuidString, chat: bench.creator.id, planID: queued.id)) == "submitted")
        #expect(model.handoffPlanControl(for: queued.id).queueState == nil)
    }
    let free = try await published(queued)
    #expect(free.queueState == nil && free.queuedAfterPlanID == nil && free.queuedAfterPlanTitle == nil)

    for _ in 0..<2 {
        #expect(try await bench.close(queued) == "submitted")
        #expect(model.handoffPlanControl(for: queued.id).closedAt != nil)
    }
    let remaining = await model.remoteSnapshot(projects: bench.shared).projects.flatMap { $0.activePlans ?? [] }
    #expect(remaining.map(\.id) == [first.id])

    // A plan whose step works stays open.
    model.state.chats.append(Chat(id: "worker", projectID: bench.main.id, title: "Worker", model: "m"))
    model.mutateHandoffPlanControl(for: first.id) { $0.stepChatIDs[first.steps[0].id] = "worker"; $0.stepLaunchStates[first.steps[0].id] = .launched }
    model.runs["worker", default: ChatRunState()].running = true
    await #expect(throws: RemoteFailure.self) { try await bench.close(first) }
    #expect(model.handoffPlanControl(for: first.id).closedAt == nil)
    #expect(try await published(first).canClose == nil)
}

@Test @MainActor func theWebSeesActivePlansOfSharedProjectsAndHandoffLinks() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let one = bench.step("One", .completed, summary: "Built it", notes: "Mind the gap"), two = bench.step("Two", in: bench.second, .staged)
    let plan = try bench.add("Plan", [one, two])
    // Its current step works in a project that is not shared, but its chat is shared.
    let outside = try bench.add("Outside", [bench.step("Elsewhere", in: bench.hidden)])
    _ = try bench.add("Secret", source: "gone", [bench.step("Only", in: bench.hidden)])
    let finished = try bench.add("Finished", [bench.step("Old", .completed)])
    func child(_ id: String, _ project: Project, parent: String) -> Chat {
        var chat = Chat(id: id, projectID: project.id, title: id.capitalized, model: "m")
        chat.handoffParentChatID = parent
        return chat
    }
    model.state.chats += [child("child", bench.second, parent: bench.creator.id), child("secret", bench.hidden, parent: bench.creator.id),
                          child("orphan", bench.main, parent: "secret")]
    model.noteHandoffLaunched(chat: "child", proposal: "card-1")
    model.refreshHandoffProposals()

    let snapshot = await model.remoteSnapshot(projects: bench.shared)
    let main = try #require(snapshot.projects.first { $0.id == bench.main.id.uuidString }), second = try #require(snapshot.projects.first { $0.id == bench.second.id.uuidString })
    #expect(main.activePlans?.map(\.id) == [outside.id] && second.activePlans?.map(\.id) == [plan.id])
    let active = try #require(second.activePlans?.first)
    #expect(active.projectID == bench.second.id.uuidString && active.countdown == nil && active.steps.allSatisfy { $0.prompt.isEmpty })
    #expect(active.steps[0].summary == "Built it" && active.steps[0].nextStepNotes == "Mind the gap")
    #expect(!snapshot.projects.flatMap { $0.activePlans ?? [] }.contains { $0.id == finished.id })

    let creator = try #require(snapshot.chats.first { $0.id == bench.creator.id })
    #expect(creator.handoffPlan?.steps.allSatisfy { !$0.prompt.isEmpty } == true)
    #expect(creator.handoffChildren == [RemoteHandoffLink(id: "child", title: "Child", projectID: bench.second.id.uuidString)])
    let started = try #require(snapshot.chats.first { $0.id == "child" })
    #expect(started.handoffParentChatID == bench.creator.id && started.handoffParentChatTitle == "Creator" && started.handoffProposalID == "card-1")
    // A chat of a project that is not shared is not named.
    #expect(try #require(snapshot.chats.first { $0.id == "orphan" }).handoffParentChatID == nil)

    #expect(model.handoffProposals.contains { $0.stepID == two.id })
    let card = try #require(creator.handoffs?.first { $0.stepID == two.id })
    #expect(card.sourceChatID == bench.creator.id && card.sourceChatTitle == "Creator")
    #expect(card.previousStepSummary == "Built it" && card.previousStepNotes == "Mind the gap")

    for index in 0..<WorkspaceModel.handoffLaunchLimit { model.noteHandoffLaunched(chat: "c\(index)", proposal: "p\(index)") }
    #expect(model.handoffProposalIDByChat.count == WorkspaceModel.handoffLaunchLimit && model.handoffProposalIDByChat["child"] == nil)
}

@Test @MainActor func aChatLaunchedFromACardNamesTheCard() async throws {
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent = PlanModelTestAgent(connection: connection, models: [
        AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"])])
    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = nil
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("remote-launch-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let bench = try RemotePlanBench(agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { bench.remove() }
    let model = bench.model
    await model.connect(connection)
    let card = HandoffProposal(id: "card-launch", sourceChatID: bench.creator.id, targetProjectID: bench.second.id, targetProjectName: bench.second.name,
                               title: "Launched", prompt: "Do it", useWorktree: false)
    try HandoffProposalInbox.write(card, directory: model.handoffProposalDirectory)
    let outcome = await model.launchHandoffProposalOutcome(card.id, projectID: bench.second.id, agent: connection, model: "gemini-4-neon", effort: "high",
                                                           title: card.title, prompt: card.prompt, useWorktree: false, openAfterLaunch: false, markWebVisible: true)
    guard case .launched(let chat) = outcome else { Issue.record("Expected .launched"); return }
    let published = await model.remoteSnapshot(projects: bench.shared).chats.first { $0.id == chat.id }
    #expect(published?.handoffProposalID == card.id && published?.handoffParentChatID == bench.creator.id)
}

@Test @MainActor func theWebResolvesAnAutonomyEventAndSeesWhatWasSettled() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let event = OverviewAutonomyEvent(episodeKey: "a", kind: .queueBlocked, tone: .warning, title: "Blocked", projectID: bench.main.id, needsAttention: true)
    let secret = OverviewAutonomyEvent(episodeKey: "b", kind: .userDecision, tone: .warning, title: "Secret", projectID: bench.hidden.id, needsAttention: true)
    let stored = try #require(await model.autonomyIntake.recordOverviewEvent(event)), hidden = try #require(await model.autonomyIntake.recordOverviewEvent(secret))
    func resolve(_ id: UUID, project: Project) async throws -> String {
        try await model.executeRemote(.resolveAutonomyEvent(owner: "o", device: "d", project: project.id.uuidString, eventID: id.uuidString.lowercased()))
    }
    await #expect(throws: RemoteFailure.self) { try await resolve(stored.id, project: bench.second) }
    await #expect(throws: RemoteFailure.self) { try await resolve(hidden.id, project: bench.main) }
    await #expect(throws: RemoteFailure.self) { try await resolve(hidden.id, project: bench.hidden) }
    await #expect(throws: RemoteFailure.self) { try await resolve(UUID(), project: bench.main) }
    for _ in 0..<2 {
        #expect(try await resolve(stored.id, project: bench.main) == "submitted")
        #expect(model.autonomyIntake.overviewEvents.first { $0.id == stored.id }?.resolvedAt != nil)
    }
    #expect(model.autonomyIntake.openOverviewEvents.map(\.id) == [hidden.id])

    let now = Date()
    for (index, project) in [bench.second.id, nil, bench.hidden.id].enumerated() {
        model.attentionState.recordDone(OverviewDoneEntry(id: "done-\(index)", projectID: project, chatID: index == 0 ? bench.creator.id : nil, title: "Done \(index)", at: now))
    }
    let snapshot = await model.remoteSnapshot(projects: bench.shared)
    let done = Dictionary(uniqueKeysWithValues: snapshot.projects.map { ($0.id, $0.recentDone ?? []) })
    #expect(done[bench.main.id.uuidString]?.map(\.id) == ["done-1"] && done[bench.main.id.uuidString]?.first?.projectID == nil)
    let item = try #require(done[bench.second.id.uuidString]?.first)
    #expect(item == RemoteRecentDoneItem(id: "done-0", projectID: bench.second.id.uuidString, chatID: bench.creator.id, title: "Done 0",
                                         at: WorkspaceModel.remoteTimestampFormatter.string(from: now)))
    for index in 0..<30 { model.attentionState.recordDone(OverviewDoneEntry(id: "more-\(index)", projectID: bench.main.id, chatID: nil, title: "More", at: now)) }
    let capped = await model.remoteSnapshot(projects: bench.shared).projects.reduce(0) { $0 + ($1.recentDone?.count ?? 0) }
    #expect(capped == RemoteRecentDoneItem.snapshotLimit)
}

@Test @MainActor func theWebDismissesAnIncidentOnceAndForAll() async throws {
    let bench = try RemotePlanBench(), model = bench.model, intake = bench.model.autonomyIntake
    defer { bench.remove() }
    model.state.projects[0].autonomyMode = .groomingOnly
    #expect(intake.collect(.unexpectedRestart, .p1, code: "crash", projectID: bench.main.id))
    await intake.settle()
    let card = try #require(model.remoteBacklogCards(projectID: bench.main.id).first)
    #expect(card.actions == ["dismiss"] && card.id.hasPrefix("incident:"))
    func dismiss(_ id: String, project: Project) async throws -> String {
        try await model.executeRemote(.backlogAction(owner: "o", device: "d", project: project.id.uuidString, card: id, action: .dismiss, digest: card.digest))
    }
    await #expect(throws: RemoteFailure.self) { try await dismiss(card.id, project: bench.second) }
    #expect(try await dismiss(card.id, project: bench.main) == "submitted")
    let id = try #require(UUID(uuidString: String(card.id.dropFirst("incident:".count))))
    #expect(intake.incidents.isEmpty)
    #expect(try await intake.ledger.incident(id)?.state == .ignored)
    #expect(try await dismiss(card.id, project: bench.main) == "submitted")
    await #expect(throws: RemoteFailure.self) { try await dismiss(card.id, project: bench.second) }
    await #expect(throws: RemoteFailure.self) { try await dismiss("incident:" + UUID().uuidString, project: bench.main) }
}

@Test @MainActor func theWebLoadsABacklogSourceOnDemand() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let details = String(repeating: "Long text. ", count: 100).trimmingCharacters(in: .whitespaces)
    try Data("## Later\n\n- [ ] **Decide** [needs_decision] — \(details)\n".utf8).write(to: bench.root.appendingPathComponent("Main/BACKLOG.md"))
    model.state.projects[0].autonomyMode = .groomingOnly
    model.autonomyBacklogGrooming.script = repository.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
    model.reconcileAutonomyBacklogGrooming()
    let deadline = ContinuousClock.now + .seconds(20)
    while !model.autonomyBacklogGrooming.isSettled || model.autonomyBacklogGrooming.decisions.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let entry = try #require(model.autonomyBacklogGrooming.decisions.first), project = bench.main.id.uuidString
    func load(_ item: String, project: String) async throws -> RemoteBacklogDetail? {
        guard let answer = await MobileRemoteHost.overviewDetailAnswer(["kind": "backlog_detail", "project": project, "item": item], model: model, projects: bench.shared) else { return nil }
        return try JSONDecoder().decode(RemoteBacklogDetail.self, from: Data(try #require(answer["data"]).utf8))
    }
    let detail = try #require(try await load(entry.id, project: project))
    #expect(detail.project == project && detail.item == entry.id && detail.sourceText == entry.item.details && detail.truncated == nil)
    #expect((detail.sourceText?.count ?? 0) > RemoteBacklogCard.textLimit && detail.section == entry.item.section && detail.file == entry.item.file)
    #expect(try await load("backlog:" + entry.id, project: project)?.sourceText == entry.item.details)
    #expect(try await load("unknown", project: project) == RemoteBacklogDetail(project: project, item: "unknown"))
    #expect(try await load(entry.id, project: bench.second.id.uuidString)?.sourceText == nil)
    #expect(try await load(entry.id, project: bench.hidden.id.uuidString) == nil)
}

@Test @MainActor func aCardWhoseBodyStayedOnTheMacActsOnceTheWebLoadedIt() async throws {
    let bench = try RemotePlanBench(), model = bench.model
    defer { bench.remove() }
    let file = bench.root.appendingPathComponent("Main/runtime/overview.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/overview/overview-v1.json")
    let text = try String(contentsOf: example, encoding: .utf8).replacingOccurrences(of: "2026-12-26T11:20:00+01:00", with: "2099-12-26T11:20:00+01:00")
    var object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    let source = try #require((object["action_cards"] as? [[String: Any]])?.first { $0["id"] as? String == "R-0172" })
    // Too much text for the published copy, so the last cards lose their bodies.
    let long = String(repeating: "😀", count: 1_990)
    object["action_cards"] = (0..<8).map { index in source.merging(["id": "R-\(index)", "body": long]) { $1 } }
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    model.state.projects[0].overview = OverviewModule(enabled: true)
    model.projectOverviews.start(model: model)
    await model.projectOverviews.reread()
    let project = bench.main.id.uuidString
    let published = try #require(await model.remoteSnapshot(projects: bench.shared).projects.first { $0.id == project }?.overview?.cards?.first { $0.id == "R-7" })
    #expect(published.bodyOnMac == true && published.body == nil)
    let digest = try #require(published.digest)

    func load(_ digest: String, project: String) async throws -> RemoteOverviewCardBody? {
        guard let answer = await MobileRemoteHost.overviewDetailAnswer(["kind": "overview_card_body", "project": project, "card": "R-7", "digest": digest],
                                                                       model: model, projects: bench.shared) else { return nil }
        return try JSONDecoder().decode(RemoteOverviewCardBody.self, from: Data(try #require(answer["data"]).utf8))
    }
    #expect(try await load(digest, project: project) == RemoteOverviewCardBody(project: project, card: "R-7", digest: digest, body: long))
    let stale = try #require(try await load("old", project: project))
    #expect(stale.body == nil)
    #expect(try await load(digest, project: bench.hidden.id.uuidString) == nil)

    func click(_ digest: String, bodyLoaded: Bool?) async throws -> String {
        try await model.executeRemote(.cardAction(owner: "o", device: "d", project: project, card: "R-7", action: "send_reply", digest: digest, input: "Hello", bodyLoaded: bodyLoaded))
    }
    await #expect(throws: RemoteFailure.self) { try await click(digest, bodyLoaded: nil) }
    await #expect(throws: RemoteFailure.self) { try await click("old", bodyLoaded: true) }
    #expect(model.overviewActions.records.isEmpty)
    #expect(try await click(digest, bodyLoaded: true) == "submitted")
    #expect(model.overviewActions.records.first?.cardID == "R-7")
}

@Test @MainActor func remoteSnapshotAndWebMessagesCarryEveryMessageTimestamp() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let store = AppStore(file: folder.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(store: store, summaryResources: nil)
    let project = Project(path: folder.path)
    let source = AgentSessionReference(connection: .originalCodex, nativeID: "bg-ts")
    let chat = Chat(session: source, projectID: project.id, title: "Stage timing", model: "m")
    model.state.projects = [project]
    model.state.chats = [chat]
    try await store.save(model.state)

    let t0 = Date(timeIntervalSince1970: 1_767_000_000)
    let t1 = t0.addingTimeInterval(15)
    let t2 = t0.addingTimeInterval(75)
    var u1 = TranscriptItem(id: "u1", kind: "user", text: "Run task", createdAt: t0); u1.turnID = "turn-1"
    var a1 = TranscriptItem(id: "a1", kind: "assistant", text: "Stage 1: inspecting", createdAt: t1); a1.turnID = "turn-1"
    var a2 = TranscriptItem(id: "a2", kind: "assistant", text: "Finished",
                            timing: ResponseTiming(startedAt: t0, completedAt: t2), createdAt: t2); a2.turnID = "turn-1"
    try await store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: [u1, a1, a2]))

    // Chat is NOT currently selected on Mac (`model.chatID == nil`), yet snapshot and webMessages still carry all timestamps.
    let snap = await model.remoteSnapshot(projects: [project.id.uuidString])
    let remoteChat = try #require(snap.chats.first { $0.id == chat.id })
    let fmt = WorkspaceModel.remoteTimestampFormatter
    #expect(remoteChat.messages.map(\.at) == [fmt.string(from: t0), fmt.string(from: t1), fmt.string(from: t2)])
    #expect(remoteChat.messages.map(\.duration) == [nil, nil, 75])
    let webItems = try #require(await model.webMessages(chat.id, limit: 20))
    #expect(webItems.map(\.createdAt) == [t0, t1, t2])
    #expect(webItems.last?.timing?.completedAt == t2)

    // Full web transcript preserves timestamps from RemoteWebMessage even for older rows absent from snapshot.
    let olderAt = fmt.string(from: t0.addingTimeInterval(-600))
    let merged = remoteChat.transcript(full: [
        RemoteWebMessage(id: "old-u", seq: 0, role: "user", fullText: "Earlier prompt", at: olderAt),
        RemoteWebMessage(id: "old-a", seq: 1, role: "assistant", fullText: "Earlier reply", at: fmt.string(from: t0.addingTimeInterval(-540)), duration: 60),
        RemoteWebMessage(id: "u1", seq: 2, role: "user", fullText: "Run task", at: fmt.string(from: t0)),
        RemoteWebMessage(id: "a1", seq: 3, role: "assistant", fullText: "Stage 1: inspecting", at: fmt.string(from: t1)),
        RemoteWebMessage(id: "a2", seq: 4, role: "assistant", fullText: "Finished", at: fmt.string(from: t2), duration: 75),
    ])
    #expect(merged[0].at == olderAt && merged[0].duration == nil)
    #expect(merged[1].at == fmt.string(from: t0.addingTimeInterval(-540)) && merged[1].duration == 60)
    #expect(merged[3].at == fmt.string(from: t1) && merged[3].duration == nil)
    await model.shutdown()
}

private struct IdleWorker: CodingWorkerExecuting {
    func run(_ input: CodingWorkerExecutionInput, onProgress: @escaping @Sendable (CodingWorkerProgress) -> Void,
             onCapability: @escaping @Sendable (AgentCapabilityRecord) -> Void) async -> CodingWorkerResult { fatalError("Never started") }
    func cancel() async {}
}
extension RemoteChatMenuFixture {
    func startWorker(_ chat: String) {
        update(chat) { $0.beginCodingWorker(CodingWorkerState(id: "w-" + chat, goal: "Fix", model: "m", effort: "high", maxTurns: 9, timeoutSeconds: 60)) }
        model.codingWorkers[chat] = CodingWorkerRun(id: "w-" + chat, projectID: project.id, runner: IdleWorker())
    }
    func startTurn(_ chat: String, _ turn: String) {
        model.runs[chat] = { var run = ChatRunState(); run.running = true; run.turnID = turn; return run }()
    }
    func published(_ chat: String) async throws -> RemoteChat {
        try #require(await model.remoteSnapshot(projects: [id]).chats.first { $0.id == chat })
    }
    func stop(_ chat: String, turn: String? = nil) async throws -> String {
        try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: id, chat: chat, kind: "stop", turn: turn))
    }
}

@Test(.tags(.critical)) @MainActor func remoteStopReachesCodingWorkersAndCrossReviews() async throws {
    let fixture = try await RemoteChatMenuFixture(["worker", "review", "both", "idle"])
    let model = fixture.model, owner = fixture.owner, device = fixture.device, id = fixture.id
    await #expect(throws: RemoteFailure.self) { try await fixture.stop("idle") }
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.stopCodingWorker(owner: owner, device: device, project: id, chat: "idle")) }
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.stopCrossReview(owner: owner, device: device, project: id, chat: "idle")) }

    fixture.startWorker("worker")
    #expect(try await fixture.published("worker").codingWorkers?.map(\.status) == ["running"])
    // A turn the client still sees has ended meanwhile.
    await #expect(throws: RemoteFailure.self) { try await fixture.stop("worker", turn: "old") }
    #expect(model.isCodingWorkerActive(chatID: "worker"))
    #expect(try await fixture.stop("worker") == "stop_requested")
    #expect(!model.isCodingWorkerActive(chatID: "worker") && model.queuePauseOwner(threadID: "worker") == .user)
    #expect(try await fixture.published("worker").codingWorkers?.map(\.status) == ["cancelled"])
    fixture.startWorker("idle")
    #expect(try await model.executeRemote(.stopCodingWorker(owner: owner, device: device, project: id, chat: "idle")) == "submitted")
    #expect(!model.isCodingWorkerActive(chatID: "idle") && model.queuePauseOwner(threadID: "idle") == .user)

    // The reviewer works: the chat has no turn.
    let state = CrossReviewState(id: "r", task: "Check", totalRounds: 1, defaultReviewerModel: "m", defaultReviewerEffort: "high", rounds: [])
    fixture.update("review") { $0.crossReview = state }
    #expect(try await fixture.published("review").crossReview?.canStop == nil)
    model.crossReviews["review"] = try testCrossReview(chatID: "review", root: fixture.folder)
    #expect(try await fixture.published("review").crossReview?.canStop == true)
    #expect(try await model.executeRemote(.stopCrossReview(owner: owner, device: device, project: id, chat: "review")) == "submitted")
    #expect(model.crossReviews["review"] == nil && model.chat("review")?.crossReview?.status != .running)
    #expect(await fixture.agent.cancelledTurns.isEmpty)

    // The author works: its turn ends too.
    fixture.update("both") { $0.crossReview = state }
    model.crossReviews["both"] = try testCrossReview(chatID: "both", root: fixture.folder)
    fixture.startWorker("both")
    fixture.startTurn("both", "t")
    await #expect(throws: RemoteFailure.self) { try await fixture.stop("both") }
    #expect(try await fixture.stop("both", turn: "t") == "stop_requested")
    #expect(model.crossReviews.isEmpty && model.codingWorkers.isEmpty && model.runs["both"]?.stopRequested == true)
    #expect(await fixture.agent.cancelledTurns == ["t"])
    model.runs["both"] = nil
    await fixture.close()
}

@Test(.tags(.critical)) @MainActor func remoteRetryRepeatsOnlyTheStuckTurnTheUserSaw() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model, now = Date()
    func retry(_ turn: String) async throws -> String {
        try await model.executeRemote(.retryStuckTurn(owner: fixture.owner, device: fixture.device, project: fixture.id, chat: "a", turn: turn))
    }
    fixture.startTurn("a", "t")
    model.beginTurnStallWatch(chatID: "a", turnID: "t", now: now.addingTimeInterval(-600))
    model.noteTurnPrompt("Fix it", chatID: "a", turnID: "t")
    #expect(try await fixture.published("a").canRetryStuckTurn == nil)
    await #expect(throws: RemoteFailure.self) { try await retry("t") }
    model.turnStallClock.lastCheck = now
    model.checkStalledTurns(now: now)
    #expect(try await fixture.published("a").canRetryStuckTurn == true)
    await #expect(throws: RemoteFailure.self) { try await retry("older") }
    #expect(await fixture.agent.cancelledTurns.isEmpty)

    // Without a confirmed interruption nothing is sent again.
    await fixture.agent.loseAnswers(true)
    do { _ = try await retry("t"); Issue.record("Not refused") } catch { #expect(isUncertain(error)) }
    #expect(model.queuedMessages.isEmpty)
    await fixture.agent.loseAnswers(false)
    #expect(try await retry("t") == "submitted")
    #expect(model.queuedMessages.map(\.text) == ["Fix it"] && model.runs["a"]?.priorityMessageID == model.queuedMessages.first?.id)
    #expect(try await fixture.published("a").canRetryStuckTurn == nil)
    await #expect(throws: RemoteFailure.self) { try await retry("t") }
    #expect(model.queuedMessages.count == 1)
    model.state.queuedMessages = []
    model.runs["a"] = nil
    await fixture.close()
}

@Test @MainActor func remoteLimitResumeArmsCancelsAndDismisses() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model
    func choose(_ choice: String) async throws -> String {
        try await model.executeRemote(.limitResume(owner: fixture.owner, device: fixture.device, project: fixture.id, chat: "a", choice: choice))
    }
    #expect(try await fixture.published("a").limitResume == nil)
    await #expect(throws: RemoteFailure.self) { try await choose("arm") }
    // Without a known reset only a dismissal works.
    fixture.update("a") { $0.limitResume = LimitResume(resetsAt: nil) }
    #expect(try await fixture.published("a").limitResume == RemoteLimitResume(canArm: false))
    await #expect(throws: RemoteFailure.self) { try await choose("arm") }

    let reset = Date(timeIntervalSince1970: 4_000_000_000), format = WorkspaceModel.remoteTimestampFormatter.string(from:)
    fixture.update("a") { $0.limitResume = LimitResume(resetsAt: reset) }
    await #expect(throws: RemoteFailure.self) { try await choose("cancel") }
    #expect(try await choose("arm") == "submitted")
    let armed = try await fixture.published("a")
    #expect(armed.limitResume == RemoteLimitResume(resetsAt: format(reset), continueAt: format(reset.addingTimeInterval(LimitResume.margin)), canArm: false))
    #expect(armed.limitContinueAt == armed.limitResume?.continueAt)
    await #expect(throws: RemoteFailure.self) { try await choose("arm") }
    #expect(try await choose("cancel") == "submitted")
    #expect(try await fixture.published("a").limitResume?.canArm == true)
    fixture.startTurn("a", "t")
    #expect(try await fixture.published("a").limitResume == nil)
    await #expect(throws: RemoteFailure.self) { try await choose("dismiss") }
    model.runs["a"] = nil
    #expect(try await choose("dismiss") == "submitted")
    #expect(model.chat("a")?.limitResume == nil)
    await fixture.close()
}

@Test @MainActor func remoteStoppedChatPublishesStoppedFlagAndClearsWhenNotResumable() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model
    #expect(model.canContinueStoppedChat("a") == false)
    #expect(try await fixture.published("a").stopped == nil)

    fixture.update("a") { $0.lastTurnOutcome = .cancelled }
    #expect(model.canContinueStoppedChat("a") == true)
    #expect(try await fixture.published("a").stopped == true)

    // Running hides the stopped continuation affordance.
    fixture.startTurn("a", "t")
    #expect(model.canContinueStoppedChat("a") == false)
    #expect(try await fixture.published("a").stopped == nil)
    model.runs["a"] = nil
    #expect(try await fixture.published("a").stopped == true)

    // A usage-limit stop owns its own continuation bar.
    fixture.update("a") { $0.limitResume = LimitResume(resetsAt: nil) }
    #expect(model.canContinueStoppedChat("a") == false)
    #expect(try await fixture.published("a").stopped == nil)
    fixture.update("a") { $0.limitResume = nil }
    #expect(try await fixture.published("a").stopped == true)

    // A completed turn is no longer stopped.
    fixture.update("a") { $0.lastTurnOutcome = .completed }
    #expect(model.canContinueStoppedChat("a") == false)
    #expect(try await fixture.published("a").stopped == nil)
    await fixture.close()
}

@Test @MainActor func remoteStopsOneRunningBackgroundTaskOrAll() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model
    func stop(_ task: String?) async throws -> String {
        try await model.executeRemote(.stopBackgroundTask(owner: fixture.owner, device: fixture.device, project: fixture.id, chat: "a", task: task))
    }
    model.activity.replaceBackgroundTasks(["a": [AgentBackgroundTask(id: "b", kind: .shell, title: "build", startedAt: Date()),
                                                 AgentBackgroundTask(id: "old", kind: .shell, title: "done", status: .completed, startedAt: Date())]])
    for unknown in ["old", "missing"] { await #expect(throws: RemoteFailure.self) { try await stop(unknown) } }
    // A row that has already stopped needs no request to the agent and is not an error.
    model.activity.replaceSubagents(["a": [AgentSubagent(id: "gone", title: "Audit", type: nil, prompt: "", background: true, depth: 1, status: .stopped, startedAt: Date())]])
    #expect(try await stop("gone") == "submitted")
    #expect(await fixture.agent.stoppedTasks.isEmpty)
    #expect(try await stop("b") == "submitted")
    #expect(try await stop(nil) == "submitted")
    #expect(await fixture.agent.stoppedTasks == ["b", nil])
    await fixture.agent.loseAnswers(true)
    do { _ = try await stop("b"); Issue.record("Not refused") } catch { #expect(isUncertain(error)) }
    fixture.update("a") { $0.archived = true }
    await #expect(throws: RemoteFailure.self) { try await stop("b") }
    #expect(await fixture.agent.stoppedTasks.count == 3)
    await fixture.close()
}

@Test @MainActor func remoteHostNoticesHealthAlertAndAutoSummary() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model, owner = fixture.owner, device = fixture.device, id = fixture.id
    let second = Project(path: fixture.folder.appendingPathComponent("second").path)
    model.state.projects.append(second)
    func projects() async -> [RemoteProject] { await model.remoteSnapshot(projects: [id, second.id.uuidString]).projects }
    func dismiss(_ notice: String, _ text: String?) async throws -> String {
        try await model.executeRemote(.dismissHostNotice(owner: owner, device: device, project: id, notice: notice, text: text))
    }
    model.error = nil; model.warning = nil
    #expect(await projects().allSatisfy { $0.hostNotices == nil && $0.hostHealthAlert == nil })
    model.error = String(repeating: "x", count: 600); model.warning = "Careful"
    let notices = await projects().map(\.hostNotices)
    let seen = try #require(notices.first??.error)
    #expect(seen.count == 500 && notices.first??.warning == "Careful" && notices.last == .some(nil))
    model.error = "Newer"
    await #expect(throws: RemoteFailure.self) { try await dismiss("error", seen) }
    #expect(model.error == "Newer")
    #expect(try await dismiss("error", "Newer") == "submitted")
    #expect(model.error == nil && model.warning == "Careful")
    #expect(try await dismiss("warning", nil) == "submitted")
    #expect(model.warning == nil)

    func alert(_ seconds: Double) -> HostHealthAlert {
        HostHealthAlert(crashCount: 3, latestCrashAt: Date(timeIntervalSince1970: seconds), latestReportName: "syspolicyd.ips", lastFixture: nil)
    }
    func hide(_ event: String) async throws -> String {
        try await model.executeRemote(.dismissHostHealthAlert(owner: owner, device: device, project: id, id: event))
    }
    model.handleHostHealthUpdate(alert: alert(1), shouldNotify: false)
    let shown = await projects().map(\.hostHealthAlert)
    #expect(shown.first??.id == alert(1).eventID && shown.first??.crashCount == 3 && shown.last == .some(nil))
    await #expect(throws: RemoteFailure.self) { try await hide("other") }
    #expect(try await hide(alert(1).eventID) == "submitted")
    model.handleHostHealthUpdate(alert: alert(1), shouldNotify: false)
    #expect(await projects().first?.hostHealthAlert == nil && model.hostHealthAlert != nil)
    model.handleHostHealthUpdate(alert: alert(2), shouldNotify: false)
    #expect(await projects().first?.hostHealthAlert?.id == alert(2).eventID && model.dismissedHostHealthEventID == nil)
    model.handleHostHealthUpdate(alert: nil, shouldNotify: false)

    let key = TurnProgress.autoSummaryPreferenceKey, previous = UserDefaults.standard.object(forKey: key)
    defer { UserDefaults.standard.set(previous, forKey: key) }
    let enabled = !TurnProgress.isAutoSummaryEnabled
    #expect(try await model.executeRemote(.setTurnProgressAutoSummary(owner: owner, device: device, project: id, enabled: enabled)) == "submitted")
    #expect(TurnProgress.isAutoSummaryEnabled == enabled)
    UserDefaults.standard.set(previous, forKey: key)
    let summaries = await projects().map(\.turnProgressAutoSummary)
    #expect(summaries == [TurnProgress.isAutoSummaryEnabled, nil])
    await fixture.close()
}

@Test @MainActor func remoteLanguageCommandSavesTheLanguage() async throws {
    let fixture = try await RemoteChatMenuFixture(["a"]), model = fixture.model, defaults = UserDefaults.standard
    // Other tests read the language of the process, so the command chooses the one it already has; only the saved one differs.
    let language = L10n.language, keys = [AppLanguage.preferenceKey, "AppleLanguages"]
    let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
    let previous = keys.map { defaults.persistentDomain(forName: domain)?[$0] }
    defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
    defaults.removeObject(forKey: AppLanguage.preferenceKey)
    _ = await model.remoteSnapshot(projects: [fixture.id])
    #expect(!model.remoteChatCache.isEmpty)
    let command = try RemoteCommand.setLanguage(owner: fixture.owner, device: fixture.device, project: fixture.id, language: language)
    #expect(try await model.executeRemote(command) == "submitted")
    #expect(defaults.string(forKey: AppLanguage.preferenceKey) == language.rawValue && L10n.language == language && model.remoteChatCache.isEmpty)
    #expect(try await model.executeDirectRemote(command) == "submitted")
    var unknown = command
    unknown.text = unknown.text.replacingOccurrences(of: "\"\(language.rawValue)\"", with: "\"de\"")
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(unknown) }
    #expect(L10n.language == language)
    await fixture.close()
}

@Test @MainActor func originalsAreAcceptedWhateverAnOlderBuildStored() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appendingPathComponent("config.json")
    try Data(#"{"url":"https://x.invalid","key":"k","device":"d","attachmentsEnabled":false,"active":false}"#.utf8).write(to: config)
    let host = MobileRemoteHost(setupFile: folder.appendingPathComponent("setup.json"), configFile: config)
    #expect(host.url == "https://x.invalid" && host.attachmentsEnabled)
}

// MARK: pages of the live channel

/// One connected Codex chat with pending requests.
@MainActor private func pendingFixture(_ folder: URL) async throws
    -> (model: WorkspaceModel, project: Project, codex: CompactionStubAgent, chat: Chat, ask: (AgentInteraction.Kind, String) -> AgentInteraction) {
    let (model, project, codex, _) = try await remoteContextFixture(folder)
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "native-1")
    let chat = Chat(session: session, projectID: project.id, title: "Asks", model: "gpt-6.2-sol")
    model.state.chats = [chat]
    return (model, project, codex, chat, { kind, details in
        let interaction = AgentInteraction(id: UUID(), session: session, turn: "t", kind: kind, reason: "Needs the network", details: details, canAllowTurn: true, origin: .tool)
        model.pending.append(PendingAction(interaction: interaction, threadID: chat.id))
        return interaction
    })
}
/// Loads every page as the web does; each one but the last names the next and has no digest.
@MainActor private func loadPages<Page: Decodable>(_ kind: String, _ fields: [String: String], model: WorkspaceModel, project: Project,
                                                   next: (Page) -> Int?, digest: (Page) -> String?) throws -> [Page] {
    var pages: [Page] = [], offset: Int? = 0
    while let current = offset {
        let answer = try #require(MobileRemoteHost.chatDetailAnswer(fields.merging(["kind": kind, "offset": String(current)]) { $1 }, model: model, projects: [project.id.uuidString]))
        let data = Data(try #require(answer["data"]).utf8)
        #expect(data.count <= 32_768 && answer["offset"] == String(current))
        let page = try JSONDecoder().decode(Page.self, from: data)
        pages.append(page); offset = next(page)
        #expect((digest(page) == nil) == (offset != nil))
    }
    return pages
}

@Test(.tags(.critical)) @MainActor func aLongApprovalNeedsTheDigestOfItsWholeText() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-long-approval-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, codex, chat, ask) = try await pendingFixture(folder)
    let details = String(repeating: "echo \"привет 👩‍💻\"\r\n\u{1}", count: 2_500), action = ask(.approval(canAllow: true), details)
    let approval = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.approvals.first)
    #expect(details.count > RemoteApproval.detailsLimit && !approval.canAllow && approval.detailsTruncated == true && approval.canAllowAfterLoad == true)
    #expect(approval.detailsLength == details.count && approval.canAllowTurn == true && approval.canAllowChat == nil && approval.reason == "Needs the network")
    #expect(approval.explanation?.contains("Запрос получен") == true && approval.explanationEn?.contains("came from a tool") == true)

    let request = ["chat": chat.id, "approval": action.id.uuidString.lowercased()]
    let pages: [RemoteApprovalDetail] = try loadPages("approval_detail", request, model: model, project: project, next: \.nextOffset, digest: \.digest)
    let digest = try #require(pages.last?.digest)
    #expect(pages.count > 1 && pages.map(\.text).joined().utf8.elementsEqual(details.utf8) && pages.allSatisfy { $0.totalChars == details.count })
    #expect(digest == RemoteQueuedMessage.textHash(details))
    for bad in [["offset": "-1"], ["offset": String(details.count)], ["approval": "x"], ["chat": "missing"]] {
        #expect(MobileRemoteHost.chatDetailAnswer(request.merging(["kind": "approval_detail"]) { $1 }.merging(bad) { $1 }, model: model, projects: [project.id.uuidString]) == nil)
    }
    #expect(MobileRemoteHost.chatDetailAnswer(request.merging(["kind": "approval_detail"]) { $1 }, model: model, projects: []) == nil)

    func allow(_ text: String) async throws -> String {
        try await model.executeRemote(RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: chat.id, kind: "allow", text: text, approval: action.id.uuidString))
    }
    let wrong = RemoteQueuedMessage.textHash("other")
    for text in ["", "allow-full", "allow-turn", "allow-chat", "allow-full:", "allow-full:" + wrong, "allow-turn:" + wrong, "allow-chat:" + digest, "allow-all:" + digest, digest] {
        await #expect(throws: RemoteFailure.self, "\(text)") { try await allow(text) }
    }
    #expect(await codex.answers.isEmpty && model.pending.count == 1)
    #expect(try await allow("allow-turn:" + digest) == "submitted")
    guard case .allowTurn = await codex.answers.first else { Issue.record("Not allowed for the turn"); return }
    // Answered: neither the decision nor the text is available again.
    await #expect(throws: RemoteFailure.self) { try await allow("allow-full:" + digest) }
    let gone: [RemoteApprovalDetail] = try [JSONDecoder().decode(RemoteApprovalDetail.self, from: Data(try #require(
        MobileRemoteHost.chatDetailAnswer(request.merging(["kind": "approval_detail"]) { $1 }, model: model, projects: [project.id.uuidString])?["data"]).utf8))]
    #expect(gone[0].notFound == true && gone[0].digest == nil && gone[0].text.isEmpty)
    #expect(await codex.answers.count == 1)

    let short = ask(.approval(canAllow: true), "ls")
    await #expect(throws: RemoteFailure.self, "A short request keeps its own command") {
        try await model.executeRemote(RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: chat.id, kind: "allow",
                                                    text: "allow-full:" + RemoteQueuedMessage.textHash("ls"), approval: short.id.uuidString))
    }
    await model.shutdown()
}

@Test(.tags(.critical)) @MainActor func aLargeFormIsAnsweredOnlyWholeAndNeverWithASecret() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-large-form-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, codex, chat, ask) = try await pendingFixture(folder)
    func field(_ index: Int, secret: Bool = false, required: Bool = true) -> AgentInteraction.Field {
        .init(id: "f\(index)", text: String(repeating: "Вопрос \(index) ", count: 250), options: index == 0 ? (0..<20).map { .init(label: "Option \($0)", value: "v\($0)") } : [],
              secret: secret, required: required, allowsCustomAnswer: index != 0)
    }
    let secret = ask(.form(message: "Sign in", fields: (0..<9).map { field($0, secret: $0 == 8) }), "")
    let form = ask(.form(message: "Set up", fields: (0..<12).map { field($0, required: $0 != 11) }), "")
    for _ in 0..<4 { _ = ask(.questions([.init(id: "q", text: "Which?", options: [], secret: false, required: true)]), "") }
    let published = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.interactions)
    #expect(published.count == 6 && published[0].macOnly == "secret" && !published[0].canAnswer && published[1].macOnly == "tooLarge" && published[2].canAnswer)

    #expect(RemoteInteraction.full(for: secret) == nil && RemoteInteraction.fullDigest(for: secret) == nil)
    let refused = try #require(MobileRemoteHost.chatDetailAnswer(["kind": "interaction_detail", "chat": chat.id, "interaction": secret.id.uuidString], model: model,
                                                                 projects: [project.id.uuidString])?["data"])
    let empty = try JSONDecoder().decode(RemoteInteractionDetail.self, from: Data(refused.utf8))
    #expect(empty.notFound == true && empty.chunk.isEmpty && empty.digest == nil)

    let pages: [RemoteInteractionDetail] = try loadPages("interaction_detail", ["chat": chat.id, "interaction": form.id.uuidString], model: model, project: project,
                                                         next: \.nextOffset, digest: \.digest)
    let text = pages.map(\.chunk).joined(), digest = try #require(pages.last?.digest), whole = try JSONDecoder().decode(RemoteInteraction.self, from: Data(text.utf8))
    #expect(pages.count > 1 && digest == RemoteQueuedMessage.textHash(text) && whole == RemoteInteraction.full(for: form))
    #expect(whole.questions.count == 12 && whole.questions[0].options.count == 20 && !whole.questions[0].allowsOther && whole.canAnswer)

    func answer(_ interaction: AgentInteraction, _ digest: String, _ answers: [String: String]) async throws -> String {
        try await model.executeRemote(.answerInteraction(owner: "o", device: "d", project: project.id.uuidString, chat: chat.id, interaction: interaction.id.uuidString,
                                                         digest: digest, answers: answers))
    }
    var answers = Dictionary(uniqueKeysWithValues: (0..<11).map { ("f\($0)", $0 == 0 ? "Option 15" : "Answer \($0)") })
    await #expect(throws: RemoteFailure.self) { try await answer(form, RemoteQueuedMessage.textHash("other"), answers) }
    await #expect(throws: RemoteFailure.self) { try await answer(secret, digest, answers) }
    for (key, value) in [("f0", "Option 99"), ("f3", " "), ("f10", String(repeating: "x", count: RemoteInteraction.answerBytes + 1)), ("unknown", "x")] {
        await #expect(throws: RemoteFailure.self, "\(key)") { try await answer(form, digest, answers.merging([key: value]) { $1 }) }
    }
    #expect(await codex.answers.isEmpty && model.pending.count == 6)
    #expect(try await answer(form, digest, answers) == "submitted")
    answers["f0"] = "v15"
    guard case .answers(let sent) = await codex.answers.first else { Issue.record("Not answered"); return }
    #expect(sent == answers, "The agent gets the value of the option")
    await #expect(throws: RemoteFailure.self) { try await answer(form, digest, answers) }
    #expect(await codex.answers.count == 1 && model.pending.count == 5)
    // The same key carries the options of a backlog decision.
    let decision = try JSONDecoder().decode(RemoteControl.self, from: Data(#"{"action":"backlog_action","answers":[1,-1]}"#.utf8))
    #expect(decision.answers?.options == [1, -1] && decision.answers?.values == nil)
    await model.shutdown()
}

@Test @MainActor func theWebLoadsTheWholeMessageQueue() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-queue-list-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project, _, chat, _) = try await pendingFixture(folder)
    model.state.queuedMessages = (0..<70).map {
        QueuedMessage(id: "q\($0)", threadID: chat.id, projectID: project.id, text: String(repeating: "\u{1}", count: 600), model: "gpt-6.2-sol", effort: "medium")
    }
    let published = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
    #expect(published.queue?.count == 10 && published.queueCount == 70)
    var items = published.queue ?? [], offset: Int? = items.count
    while let current = offset {
        let data = try #require(MobileRemoteHost.chatDetailAnswer(["kind": "queue_list", "chat": chat.id, "offset": String(current)], model: model,
                                                                  projects: [project.id.uuidString])?["data"])
        let page = try JSONDecoder().decode(RemoteQueueList.self, from: Data(data.utf8))
        #expect(data.utf8.count <= RemoteQueueList.maxEncodedBytes && page.total == 70 && page.offset == current)
        items += page.items; offset = page.nextOffset
    }
    #expect(items.map(\.id) == (0..<70).map { "q\($0)" } && items.allSatisfy { $0.truncated == true })
    await model.shutdown()
}

@Test @MainActor func theWebPagesThroughTheBacklogOfSharedProjects() async throws {
    let bench = try RemotePlanBench(), model = bench.model, main = bench.main.id.uuidString
    defer { bench.remove() }
    model.backlogStore.listOverride = { project in
        BacklogHostSnapshot(items: (0..<(project.id == bench.main.id ? 45 : 1)).map {
            BacklogHostItem(source: "local", title: "\(project.name) \($0)", readiness: $0 == 0 ? "deferred" : "raw", itemKey: "\(project.id) \($0)", contentHash: "h")
        })
    }
    await model.backlogStore.refreshAll(model: model)
    func load(_ fields: [String: String]) throws -> RemoteBacklogCardsPage? {
        guard let answer = MobileRemoteHost.backlogCardsAnswer(fields, model: model, projects: bench.shared) else { return nil }
        return try JSONDecoder().decode(RemoteBacklogCardsPage.self, from: Data(try #require(answer["data"]).utf8))
    }
    let first = try #require(try load(["project": main]))
    #expect(first.cards.count == 20 && first.total == 44 && first.nextOffset == 20 && first.cards[0].status == "raw" && first.cards[0].actions.first == "approve_ready")
    let last = try #require(try load(["project": main, "offset": "40", "sort": "file"]))
    #expect(last.cards.count == 4 && last.nextOffset == nil)
    #expect(try load(["project": main, "status": "deferred"])?.total == 1 && load(["project": main, "offset": "-5"])?.offset == 0)
    // Without a project, only the shared ones are listed.
    #expect(try load(["status": "all"])?.total == 44 + bench.shared.count)
    #expect(try load(["project": bench.hidden.id.uuidString]) == nil && load(["project": "x"]) == nil && load(["status": "future"]) == nil)

    let snapshot = await model.remoteSnapshot(projects: bench.shared)
    #expect(snapshot.remoteCapabilities == ["assistant_briefing_v1", "backlog_cards_v1", "confirm_manual_live_v1"])
    #expect(snapshot.projects.map(\.remoteCapabilities) == [["assistant_briefing_v1", "backlog_cards_v1", "confirm_manual_live_v1"]] + Array(repeating: nil, count: snapshot.projects.count - 1))
    let project = try #require(snapshot.projects.first { $0.id == main }), summary = try #require(project.backlogSummary)
    #expect(summary.total == 45 && summary.deferred == 1 && summary.raw == 44 && summary.pendingInbox == 0)
    #expect(try JSONEncoder().encode(summary).count < 1024)
    #expect(project.backlogItems?.count == 45)

    var history = DirectSnapshotHistory(start: 1)
    _ = history.record(snapshot)
    #expect(history.delta(since: 1, device: "d", owner: "o")?.device.snapshot.remoteCapabilities == RemoteSnapshot.currentCapabilities)
}

@Test func aBacklogCardsPageFitsOnePacketAndItsCommandIsChecked() throws {
    let entries = (0..<20).map { RemoteBacklogCardEntry(id: "\($0)", project: "p", title: String(repeating: "\u{1}", count: 900), summary: String(repeating: "\u{1}", count: 900), source: "hub", digest: "h") }
    let page = try JSONDecoder().decode(RemoteBacklogCardsPage.self, from: Data(RemoteBacklogCardsPage(cards: entries, offset: 20, total: 40).encodedJSON().utf8))
    #expect((1..<20).contains(page.cards.count) && page.nextOffset == 20 + page.cards.count && page.total == 40)
    #expect(page.cards[0].title.count == RemoteBacklogCardEntry.textLimit)

    let project = UUID().uuidString
    func command(card: String = "k", digest: String = "h", input: String? = nil) throws -> RemoteCommand {
        try .backlogCardAction(owner: "o", device: "d", project: project, card: card, action: .closeDuplicate, digest: digest, input: input)
    }
    try command().validate()
    #expect(try command().control().cardAction == "close_duplicate" && command().chat == "backlog-item:k")
    var unknown = try command()
    unknown.text = unknown.text.replacingOccurrences(of: "close_duplicate", with: "start_now")
    for bad in [try command(card: ""), try command(digest: ""), try command(input: String(repeating: "x", count: 1_001)), unknown] {
        #expect(throws: RemoteFailure.self) { try bad.validate() }
    }
}

// MARK: assistant

/// A project with the assistant's decisions, and the two ways that the web reaches them.
@MainActor private final class RemoteAssistantRig {
    let fixture: BatchPoolFixture, session = UUID()
    var model: WorkspaceModel { fixture.model }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var project: Project { model.state.projects[0] }

    init() async throws {
        fixture = try await BatchPoolFixture()
        model.assistantEngine.baseCommit = { _ in "base" }
    }
    func finish() async {
        await model.setAssistantMode(.off)
        await fixture.finish()
    }

    /// A live decision with its backlog item and its run; with `commit` the run is published.
    func decide(_ key: String, commit: String? = nil) async throws -> AssistantDecisionRecord {
        let start = Date().addingTimeInterval(-60), hash = String(repeating: "c", count: 64)
        let decision = AssistantDecisionRecord(episodeKey: "episode:" + key, projectID: project.id, mode: .live, action: AssistantActionKind.makeReversibleDecisionAndEnqueue.rawValue, title: key,
                                               itemKey: key, createdAt: start)
        try await ledger.insertAssistantDecision(decision)
        try await ledger.upsertBacklogWorkItem(.init(itemKey: key, projectID: project.id, source: "local", section: nil, title: key, contentHash: hash, backlogStatus: .ready,
                                                     statusProvenance: .assistantReversible, spec: .init(summary: key, predictedFiles: ["Sources/App/Base.swift"]), updatedAt: start))
        var run = AutonomyBacklogRun(itemKey: key, projectID: project.id, contentHash: hash, state: commit == nil ? .queued : .publishing, baseBranch: "main", baseSHA: try await fixture.main(),
                                     createdAt: start.addingTimeInterval(1))
        run.isAssistantReversible = true; run.deliveryMode = .fullCycle
        #expect(try await ledger.claimBacklogRun(run, allowAssistantReversible: true) == .claimed)
        if let commit {
            run.state = .published; run.publishedCommit = commit
            #expect(try await ledger.updateBacklogRun(run, from: .publishing))
        }
        await model.autonomyBacklogExecutor.reload()
        return decision
    }
    func stored(_ decision: AssistantDecisionRecord) async throws -> AssistantDecisionRecord { try #require(try await ledger.assistantDecision(decision.id)) }
    /// What the web shows.
    func shown(_ decision: AssistantDecisionRecord) async throws -> RemoteAssistantBriefingDecisionItem {
        let briefing = await model.remoteSnapshot(projects: model.state.remoteProjectIDs, useCache: false).projects.first?.assistantBriefing
        return try #require(briefing?.decisionsMade.first { $0.decisionID == decision.id.uuidString })
    }
    func waitingPlan() async throws -> (run: UUID, digest: String) {
        let plan = AssistantRefactorPlan(projectID: project.id, steps: [.init(title: "Step", instructions: "Do it", files: ["Sources/App/Base.swift"])],
                                         workerRoleID: AgentRoleID.autonomyBacklogWorker, baseSHA: "base")
        let run = AssistantRunRecord(episodeKey: "plan-" + UUID().uuidString, projectID: project.id, mode: .live, trigger: "test", state: .waitingUserPlan, intentPhase: AssistantEngine.planPhase,
                                     intentJSON: String(decoding: try JSONEncoder().encode(plan), as: UTF8.self))
        #expect(try await ledger.insertAssistantRun(run))
        return (run.id, plan.digest)
    }

    func command(_ control: RemoteControl, _ column: String) throws -> RemoteCommand {
        RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: column, kind: RemoteCommand.controlKind, text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    func run(_ control: RemoteControl, _ column: String) async throws { #expect(try await model.executeRemote(command(control, column)) == "submitted") }
    /// On both ways that a command can come.
    func expectRefused(_ control: RemoteControl, _ column: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let command = try command(control, column)
        for run in [model.executeRemote, model.executeDirectRemote] {
            do { _ = try await run(command); Issue.record("The command ran", sourceLocation: sourceLocation) }
            catch RemoteFailure.invalidCommand {} catch { Issue.record(error, sourceLocation: sourceLocation) }
        }
    }
    func confirm(_ action: DirectDangerousAction, _ target: String) async -> Result<DirectConfirmResponse, DirectActionError> {
        await model.confirmDirectDangerousAction(.init(action: action.rawValue, target: target), sessionID: session)
    }
    func refusal(_ action: DirectDangerousAction, _ target: String) async -> String? {
        if case .failure(let error) = await confirm(action, target) { "\(error.status) \(error.errorCode)" } else { nil }
    }
    func execute(_ action: DirectDangerousAction, _ target: String, _ token: String?) async -> Result<DirectExecuteActionResponse, DirectActionError> {
        await model.executeDirectDangerousAction(.init(action: action.rawValue, target: target, confirmationToken: token), sessionID: session)
    }
    func executionRefusal(_ action: DirectDangerousAction, _ target: String, _ token: String?) async -> String? {
        if case .failure(let error) = await execute(action, target, token) { error.errorCode } else { nil }
    }
}

@Test(.tags(.critical)) @MainActor func theAssistantIsPublishedOnTheFirstSharedProject() async throws {
    let rig = try await RemoteAssistantRig(), model = rig.model
    let other = Project(path: rig.fixture.root.appendingPathComponent("other").path)
    model.state.projects.append(other)
    model.state.projects[1].allowOfflineBacklogWorker = true
    model.state.assistantMode = .shadow; model.state.assistantShadowStartedAt = Date(); model.state.assistantEnabledProjects = [rig.project.id, other.id]
    let decision = try await rig.decide("Own")
    try await rig.ledger.insertAssistantDecision(.init(episodeKey: "foreign", projectID: other.id, mode: .live, action: AssistantActionKind.dispatchBoundedFix.rawValue, title: "Foreign"))
    _ = await model.autonomyIntake.recordOverviewEvent(.init(episodeKey: BatchPoolEntry.revertedEpisodePrefix + UUID().uuidString, kind: .batchFailure, tone: .warning, title: "Rolled back",
                                                             projectID: rig.project.id, needsAttention: true))

    let all = await model.remoteSnapshot(projects: model.state.remoteProjectIDs, useCache: false)
    #expect(all.remoteCapabilities?.contains("assistant_briefing_v1") == true)
    #expect(all.projects.map { $0.assistantBriefing != nil } == [true, false] && all.projects.map { $0.assistantStatus != nil } == [true, false])
    #expect(Set(all.projects[0].assistantBriefing?.decisionsMade.map(\.title) ?? []) == ["Own", "Foreign"])
    #expect(all.projects.map(\.allowOfflineBacklogWorker) == [false, true])
    #expect(all.projects[0].autonomyEvents?.isEmpty == false && all.projects[0].autonomy != nil, "The older fields stay")

    // A project that is not shared leaves no trace.
    let shared = await model.remoteSnapshot(projects: [rig.project.id.uuidString], useCache: false).projects
    let briefing = try #require(shared.first?.assistantBriefing), status = try #require(shared.first?.assistantStatus)
    #expect(briefing.decisionsMade.map(\.decisionID) == [decision.id.uuidString] && briefing.trulyNeedsYou.map(\.kind) == ["rollback"])
    #expect(status.mode == "shadow" && status.enabledProjectIDs == [rig.project.id.uuidString] && status.shadowRecommendedTarget == 15 && !status.canEnableEarlyLive)
    let dates = [briefing.generatedAt, briefing.decisionsMade.first?.timestamp, briefing.trulyNeedsYou.first?.createdAt, status.shadowStartedAt, status.shadowExpiresAt]
    #expect(dates.allSatisfy { $0.flatMap(ISO8601DateFormatter().date(from:)) != nil })

    // Both transports send the same JSON.
    let cloud = JSONEncoder()
    cloud.outputFormatting = DirectRemoteProtocol.encoder().outputFormatting
    #expect(try cloud.encode(briefing) == DirectRemoteProtocol.encoder().encode(briefing) && cloud.encode(status) == DirectRemoteProtocol.encoder().encode(status))
    await rig.finish()
}

@Test func anUnchangedBriefingStaysEqual() {
    let first = Date(timeIntervalSince1970: 1_000), later = Date(timeIntervalSince1970: 2_000), format = ISO8601DateFormatter().string(from:)
    func briefing(_ now: Date, _ title: String = "Dated") -> RemoteAssistantBriefing {
        .init(AssistantBriefing(generatedAt: now, trulyNeedsYou: [.init(id: "dated", kind: .quarantine, title: title, createdAt: .distantPast), .init(id: "undated", kind: .needsDecision, title: "U", createdAt: now)]),
              formatDate: format)
    }
    let published = briefing(first)
    #expect(briefing(later) != published && briefing(later).keepingDates(of: published) == published)
    let changed = briefing(later, "New").keepingDates(of: published)
    #expect(changed.generatedAt == format(later) && changed.trulyNeedsYou.last?.createdAt == format(first) && changed.trulyNeedsYou.first?.title == "New")
    #expect(briefing(later).keepingDates(of: nil) == briefing(later))
}

@Test(.tags(.critical)) @MainActor func commandsAnswerTheAssistantAndOnlyTakePowerAway() async throws {
    let rig = try await RemoteAssistantRig(), model = rig.model, id = rig.project.id.uuidString.lowercased()
    let judged = try await rig.decide("Judged"), name = judged.id.uuidString, column = RemoteControl.assistantDecisionPrefix + name.lowercased()
    var changes = 0
    let watch = model.overviewChanges.sink { changes += 1 }
    defer { watch.cancel() }

    try await rig.run(.init(action: RemoteControl.assistantDecisionFeedback, input: "Good", decisionID: name, overrideReason: "Cheaper"), column)
    #expect(try await rig.stored(judged).userFeedback == "Good")
    #expect(try await rig.stored(judged).overrideReason == "Cheaper" && changes > 0, "The direct connection hears of it too")
    let unknown = UUID().uuidString
    for (control, column) in [
        (RemoteControl(action: RemoteControl.assistantDecisionFeedback, input: " ", decisionID: name), column),
        (.init(action: RemoteControl.assistantDecisionFeedback, input: String(repeating: "x", count: AssistantDecisionRecord.textLimit + 1), decisionID: name), column),
        (.init(action: RemoteControl.assistantDecisionFeedback, input: "Good", decisionID: name), "assistant-decision:other"),
        (.init(action: RemoteControl.assistantDecisionFeedback, input: "Good", decisionID: unknown), RemoteControl.assistantDecisionPrefix + unknown.lowercased()),
        (.init(action: RemoteControl.assistantRedoDecision, digest: String(repeating: "a", count: 64), input: "Again", decisionID: name), RemoteControl.assistantRedoPrefix + name.lowercased()),
        (.init(action: RemoteControl.assistantBriefingDismiss, scope: "everything"), RemoteControl.assistantDismissPrefix + "everything"),
        (.init(action: RemoteControl.assistantBriefingDismiss, scope: "item", episodeKey: "unknown"), RemoteControl.assistantDismissPrefix + "unknown")
    ] { try await rig.expectRefused(control, column) }

    // Unpublished work is taken back without a confirmation.
    let shown = try await rig.shown(judged)
    #expect(shown.canRedo && !shown.redoRequiresDirect)
    try await rig.run(.init(action: RemoteControl.assistantRedoDecision, digest: shown.redoDigest, input: "Again", decisionID: name), RemoteControl.assistantRedoPrefix + name.lowercased())
    #expect(try await rig.stored(judged).redoState == "redo_reopened")
    try await rig.run(.init(action: RemoteControl.assistantBriefingDismiss, scope: "decision", id: name), RemoteControl.assistantDismissPrefix + name)
    #expect(try await rig.stored(judged).dismissedAt != nil)
    let viewed = try await rig.decide("Viewed")
    try await rig.run(.init(action: RemoteControl.assistantBriefingDismiss, projectOnly: true, scope: "allViewed"), RemoteControl.assistantDismissPrefix + "allViewed")
    #expect(try await rig.stored(viewed).dismissedAt != nil)

    // A plan is answered with the digest that the user saw.
    model.state.coordinatorAutonomyEnabled = true; model.state.assistantMode = .live; model.state.assistantEnabledProjects = [rig.project.id]
    let plan = try await rig.waitingPlan(), planColumn = RemoteControl.assistantPlanPrefix + plan.run.uuidString.lowercased()
    for (action, digest) in [("approve", "stale"), ("dismiss", "stale"), ("start", plan.digest)] {
        try await rig.expectRefused(.init(action: RemoteControl.assistantPlanAction, digest: digest, runID: plan.run.uuidString, planAction: action), planColumn)
    }
    #expect(try await rig.ledger.assistantRun(plan.run)?.state == .waitingUserPlan)
    try await rig.run(.init(action: RemoteControl.assistantPlanAction, digest: plan.digest, runID: plan.run.uuidString, planAction: "approve"), planColumn)
    #expect(try await rig.ledger.assistantRun(plan.run)?.state == .approved)
    try await rig.expectRefused(.init(action: RemoteControl.assistantPlanAction, digest: plan.digest, runID: plan.run.uuidString, planAction: "approve"), planColumn)

    // The mode only goes down, and `off` always works.
    let modeColumn = RemoteControl.setAssistantModePrefix + id
    for (mode, allowed) in [(AssistantMode.shadow, true), (.live, false), (.off, true), (.shadow, false), (.live, false), (.off, true)] {
        let control = RemoteControl(action: RemoteControl.setAssistantMode, mode: mode.rawValue), before = model.state.resolvedAssistantMode
        if allowed { try await rig.run(control, modeColumn) } else { try await rig.expectRefused(control, modeColumn) }
        #expect(model.state.resolvedAssistantMode == (allowed ? mode : before))
    }
    try await rig.expectRefused(.init(action: RemoteControl.setAssistantMode, mode: "off"), "assistant-mode:other")

    let workerColumn = RemoteControl.setOfflineBacklogWorkerPrefix + id
    try await rig.expectRefused(.init(action: RemoteControl.setOfflineBacklogWorker), workerColumn)
    try await rig.run(.init(action: RemoteControl.setOfflineBacklogWorker, enabled: true), workerColumn)
    try await rig.expectRefused(.init(action: RemoteControl.setOfflineBacklogWorker, enabled: false), workerColumn)
    #expect(rig.project.usesOfflineBacklogWorker)
    try await rig.expectRefused(.init(action: RemoteControl.runNeedsNetworkStandard, input: UUID().uuidString, confirmed: true), "x")
    await rig.finish()
}

@Test(.tags(.critical)) @MainActor func theAssistantGetsPowerOnlyAfterADirectConfirmation() async throws {
    let rig = try await RemoteAssistantRig(), model = rig.model
    func target(_ mode: AssistantMode, early: Bool? = nil) -> String { DirectAssistantModeTarget(mode: mode.rawValue, earlyLive: early).target }
    func evals(passed: Bool) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let status = AssistantEvalGateStatus(layer1Passed: true, replaySuitePassed: passed, criticalBucketBMisses: 0, recordedAt: Date())
        try encoder.encode(status).write(to: model.backupDataRoot.appendingPathComponent(AssistantEvalGateStatus.fileName))
    }
    #expect(await rig.refusal(.setAssistantMode, target(.off)) == "409 already_set")
    #expect(await rig.refusal(.setAssistantMode, #"{"mode":"turbo"}"#) == "400 invalid_target")
    let shadow = try await rig.confirm(.setAssistantMode, target(.shadow)).get()
    #expect(await rig.executionRefusal(.setAssistantMode, target(.shadow), nil) == "confirmation_missing")
    // A confirmation of one mode does not allow a higher one.
    #expect(await rig.executionRefusal(.setAssistantMode, target(.live, early: true), shadow.token) == "confirmation_mismatch")
    #expect(model.state.resolvedAssistantMode == .off)
    #expect(try await rig.execute(.setAssistantMode, shadow.target, shadow.token).get().ok && model.state.resolvedAssistantMode == .shadow)
    #expect(await rig.executionRefusal(.setAssistantMode, shadow.target, shadow.token) == "confirmation_reused")

    // Before enough judged decisions `live` needs both passed evals and the user's explicit early start.
    for early in [nil, true] { #expect(await rig.refusal(.setAssistantMode, target(.live, early: early)) == "409 assistant_live_not_ready") }
    try evals(passed: false)
    #expect(await rig.refusal(.setAssistantMode, target(.live, early: true)) == "409 assistant_live_not_ready")
    try evals(passed: true)
    #expect(await rig.refusal(.setAssistantMode, target(.live)) == "409 assistant_live_not_ready")
    let early = try await rig.confirm(.setAssistantMode, target(.live, early: true)).get()
    #expect(early.target == target(.live, early: true) && early.details?.contains { $0.contains("3") && $0.contains("4") } == true)
    // The evals count at the moment of the change too.
    try evals(passed: false)
    #expect(await rig.executionRefusal(.setAssistantMode, early.target, early.token) == "assistant_live_not_ready")
    #expect(model.state.resolvedAssistantMode == .shadow)
    try evals(passed: true)
    let again = try await rig.confirm(.setAssistantMode, target(.live, early: true)).get()
    #expect(try await rig.execute(.setAssistantMode, again.target, again.token).get().ok && model.state.resolvedAssistantMode == .live)

    // Enough judged decisions need no evals.
    await model.setAssistantMode(.off)
    try evals(passed: false)
    for index in 0..<AssistantStatus.recommendedShadowFeedback {
        try await rig.ledger.insertAssistantDecision(.init(episodeKey: "judged-\(index)", projectID: rig.project.id, mode: .shadow, action: AssistantActionKind.dispatchBoundedFix.rawValue, title: "J", userFeedback: "Good"))
    }
    let judged = try await rig.confirm(.setAssistantMode, target(.live, early: false)).get()
    #expect(judged.target == target(.live))
    #expect(try await rig.execute(.setAssistantMode, judged.target, judged.token).get().ok && model.state.resolvedAssistantMode == .live)

    // The network of the backlog workers.
    let project = rig.project.id.uuidString, online = DirectProjectActionTarget(project: project, value: "false").target
    #expect(await rig.refusal(.setOfflineBacklogWorker, online) == "409 already_set")
    model.setOfflineBacklogWorker(projectID: rig.project.id, enabled: true)
    #expect(await rig.refusal(.setOfflineBacklogWorker, DirectProjectActionTarget(project: project, value: "true").target) == "400 invalid_target")
    let network = try await rig.confirm(.setOfflineBacklogWorker, DirectProjectActionTarget(project: project.lowercased(), value: "false").target).get()
    #expect(network.target == online && rig.project.usesOfflineBacklogWorker)
    #expect(try await rig.execute(.setOfflineBacklogWorker, online, network.token).get().projectId == project && !rig.project.usesOfflineBacklogWorker)
    await rig.finish()
}

@Test(.tags(.critical)) @MainActor func aPublishedDecisionIsTakenBackOnceAfterADirectConfirmation() async throws {
    let rig = try await RemoteAssistantRig(), fixture = rig.fixture
    try await fixture.git(["config", "user.name", "T"]); try await fixture.git(["config", "user.email", "t@example.invalid"])
    let commit = try await fixture.commit(["Sources/App/Base.swift": "let base = 2\n"]), decision = try await rig.decide("Shipped", commit: commit), name = decision.id.uuidString
    let shown = try await rig.shown(decision), digest = try #require(shown.redoDigest)
    #expect(shown.redoRequiresDirect && shown.shippedSHA == commit)
    try await rig.expectRefused(.init(action: RemoteControl.assistantRedoDecision, digest: digest, input: "Again", confirmed: true, decisionID: name), RemoteControl.assistantRedoPrefix + name.lowercased())

    func target(_ digest: String, _ feedback: String = "Again", id: String? = nil) -> String { DirectAssistantRedoTarget(decisionID: id ?? name, expectedDigest: digest, feedback: feedback).target }
    #expect(await rig.refusal(.assistantRedoDecision, target("stale")) == "409 stale_digest")
    #expect(await rig.refusal(.assistantRedoDecision, target(digest, " ")) == "400 feedback_required")
    #expect(await rig.refusal(.assistantRedoDecision, target(digest, id: UUID().uuidString)) == "404 decision_not_found")
    #expect(await rig.refusal(.assistantRedoDecision, target(digest, id: "x")) == "400 invalid_target")
    let open = try await rig.decide("Open"), openDigest = try #require(try await rig.shown(open).redoDigest)
    #expect(await rig.refusal(.assistantRedoDecision, target(openDigest, id: open.id.uuidString)) == "409 redo_unavailable")

    let confirmed = try await rig.confirm(.assistantRedoDecision, target(digest, id: name.lowercased())).get()
    #expect(confirmed.target == target(digest) && confirmed.title.contains("Shipped") && confirmed.details?.contains { $0.contains(commit) } == true)
    #expect(try await rig.stored(decision).redoState == nil, "A confirmation alone changes nothing")
    #expect(await rig.executionRefusal(.assistantRedoDecision, target(digest, "Other"), confirmed.token) == "confirmation_mismatch")
    let answer = try await rig.execute(.assistantRedoDecision, confirmed.target, confirmed.token).get()
    #expect(answer.ok && answer.message == "redo_running")
    #expect(await rig.executionRefusal(.assistantRedoDecision, confirmed.target, confirmed.token) == "confirmation_reused")
    #expect(await rig.refusal(.assistantRedoDecision, confirmed.target) == "409 already_redone")
    let saved = try await rig.stored(decision)
    #expect(saved.redoTargetSHA == commit && saved.userFeedback == "Again")
    #expect(try await rig.ledger.batchPoolEntries().count { $0.entryID == saved.redoRunID } == 1)
    await rig.finish()
}
