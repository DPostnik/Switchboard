import AgentContract
import AppCore
import AppKit
import AppTranscript
@testable import AppUI
@testable import DirectRemote
import Foundation
import SwiftUI
import SwitchboardShared
import Testing

/// Offline: no Keychain, Tailscale, network, power assertion or system notification.
@Suite @MainActor struct DirectRemoteHostTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }
    private struct FakeServer: DirectRemoteServing {
        let failures = Box(0), starts = Box(0), stops = Box<[Bool]>([]), origins = Box<[String?]>([])
        func start() async throws -> UInt16 {
            starts.update { $0 += 1 }
            guard failures.value == 0 else { failures.update { $0 -= 1 }; throw DirectRemoteServerError.bindFailed }
            return UInt16(50_000 + starts.value)
        }
        func stop(restarting: Bool) async { stops.update { $0.append(restarting) } }
        func setPublicOrigin(_ origin: String?) async { origins.update { $0.append(origin) } }
        func setBackend(_ backend: (any DirectRemoteBackend)?) async {}
        func send(_ packet: DirectEventsPacket, to connections: Set<UUID>?) {}
    }
    /// Each start reports `.starting` and the state scripted for its port.
    private struct FakeServe: DirectServeManaging {
        let answers = Box<[Int: TailscaleServeState]>([:]), ports = Box<[Int?]>([]), stops = Box(0), rechecks = Box(0)
        let handler = Box<@Sendable (TailscaleServeState) -> Void>({ _ in })
        func setChangeHandler(_ new: @escaping @Sendable (TailscaleServeState) -> Void) async { handler.value = new }
        func start(backendPort: UInt16, environmentId: String, httpsPort: Int?) async -> TailscaleServeState {
            ports.update { $0.append(httpsPort) }
            let port = httpsPort ?? 443
            let answer = answers.value[port] ?? .running(DirectRemoteHostTests.endpoint(port))
            emit(.starting); emit(answer)
            return answer
        }
        func stop() async { stops.update { $0 += 1 }; emit(.stopped) }
        func recheck() async { rechecks.update { $0 += 1 } }
        func emit(_ state: TailscaleServeState) { handler.value(state) }
    }
    private struct FakeSocket: DirectAdminSocketing {
        let mint: @Sendable () async -> String?
        let isOpen: Box<Bool>
        func start() throws { isOpen.value = true }
        func stop() { isOpen.value = false }
    }
    private nonisolated static func endpoint(_ port: Int) -> DirectServeEndpoint { DirectServeEndpoint(dnsName: "studio.test.ts.net", httpsPort: port) }

    @MainActor private final class Rig {
        let server = FakeServer(), serve = FakeServe(), delays = Box<[Duration]>([]), refusesSave = Box(false), stored = Box<Data?>(nil)
        let isSocketOpen = Box(false), holdSleep = Box(false)
        var socket: FakeSocket?
        var isPushReady = false, isOnAC = true
        var pushes: [PushEvent] = [], notices: [DirectRemoteAlertCode] = []
        var assertions = 0, activities = 0
        var system: ((DirectRemoteSystemEvent) -> Void)?
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-remote-host-" + UUID().uuidString)
        private(set) lazy var auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { [stored] _ in stored.value }, write: { [stored, refusesSave] value, _ in
            if refusesSave.value { throw CocoaError(.fileWriteUnknown) }
            stored.value = value
        }))
        private(set) lazy var host = makeHost()

        func makeHost() -> DirectRemoteHost {
            DirectRemoteHost(configFile: folder.appendingPathComponent("config.json")) { [unowned self] in
                DirectRemoteHost.Dependencies(
                    auth: auth, attachments: DirectAttachmentsHandler(root: folder.appendingPathComponent("uploads")), server: server, serveManager: serve,
                    adminSocket: { [unowned self] mint in
                        let new = FakeSocket(mint: mint, isOpen: isSocketOpen)
                        socket = new
                        return new
                    },
                    sleep: { [delays, holdSleep] delay in
                        delays.update { $0.append(delay) }
                        if holdSleep.value { try await Task.sleep(for: .seconds(60)) } else { try Task.checkCancellation() }
                    },
                    isPushReady: { [unowned self] _ in isPushReady },
                    postPush: { [unowned self] _, event in pushes.append(event) },
                    postLocalNotification: { [unowned self] code in notices.append(code) },
                    isOnACPower: { [unowned self] in isOnAC },
                    acquirePowerAssertion: { [unowned self] in assertions += 1; return 7 },
                    releasePowerAssertion: { [unowned self] id in #expect(id == 7); assertions -= 1 },
                    beginActivity: { [unowned self] in activities += 1; return NSObject() },
                    endActivity: { [unowned self] _ in activities -= 1 },
                    observeSystemEvents: { [unowned self] handler in system = handler; return { [unowned self] in system = nil } },
                    webDist: { _ in (.ok, nil) },
                    sshHostPublicKey: { nil })
            }
        }
        func reach(_ state: DirectRemoteHostState, _ location: SourceLocation = #_sourceLocation) async {
            await eventually(location) { self.host.state == state }
        }
        func eventually(_ location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
            for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
            #expect(condition(), "state: \(host.state)", sourceLocation: location)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func bindRetriesThreeTimesAndReportsOnce() async {
        let rig = Rig()
        rig.server.failures.value = 4
        await rig.host.enable()
        #expect(rig.host.state == .bindFailed)
        #expect(rig.server.starts.value == 4)
        #expect(rig.delays.value == [.seconds(5), .seconds(15), .seconds(40)])
        #expect(rig.notices == [.bindFailed] && rig.pushes.isEmpty)
        #expect(rig.serve.ports.value.isEmpty)
        await rig.host.retry()
        await rig.reach(.running(Self.endpoint(443)))
        #expect(rig.notices == [.bindFailed])
        #expect(rig.host.actionError == nil)
        await rig.host.disable()
    }

    @Test func disablingEndsTheRetryAndNothingStartsLater() async {
        let rig = Rig()
        rig.server.failures.value = 100
        rig.holdSleep.value = true
        let enabling = Task { await rig.host.enable() }
        await rig.eventually { rig.delays.value.count == 1 }
        await rig.host.disable()
        await enabling.value
        #expect(rig.host.state == .stopped && rig.notices.isEmpty)
        #expect(rig.serve.ports.value.isEmpty)
    }

    @Test func alertsAreEdgeTriggeredAndPreferPhonePush() async throws {
        let rig = Rig()
        await rig.host.enable()
        await rig.reach(.running(Self.endpoint(443)))
        rig.serve.emit(.funnelBlocked(port: 443))
        await rig.reach(.funnelBlocked(port: 443))
        rig.serve.emit(.starting); rig.serve.emit(.funnelBlocked(port: 443))
        rig.host.systemWillSleep(); rig.host.systemDidWake()
        await rig.reach(.running(Self.endpoint(443)))
        #expect(rig.notices == [.funnelEnabled], "The same problem is reported once")
        rig.isPushReady = true
        rig.serve.emit(.funnelBlocked(port: 443))
        await rig.reach(.funnelBlocked(port: 443))
        #expect(rig.notices == [.funnelEnabled])
        let push = try #require(rig.pushes.first)
        #expect(rig.pushes.count == 1 && push.subject == .directRemoteAlert(code: .funnelEnabled) && push.chat == nil)
        rig.serve.emit(.running(Self.endpoint(443)))
        await rig.reach(.running(Self.endpoint(443)))
        rig.serve.emit(.funnelBlocked(port: 443))
        await rig.reach(.funnelBlocked(port: 443))
        #expect(rig.pushes.count == 2 && Set(rig.pushes.map(\.id)).count == 2, "The outbox drops a repeated ID")
        await rig.host.disable()
    }

    @Test func aProblemThatOutlastsSleepIsNotReportedAgain() async {
        let rig = Rig(), conflict = DirectRemoteHostState.tailscaleConflict(port: 443, alternatives: [8443])
        rig.serve.answers.value[443] = .conflict(port: 443, alternatives: [8443])
        await rig.host.enable()
        await rig.reach(conflict)
        rig.host.systemWillSleep()
        #expect(rig.host.state == .sleeping)
        rig.host.systemDidWake()
        await rig.reach(conflict)
        #expect(rig.notices == [.tailscaleConflict])
        await rig.host.disable()
    }

    @Test func sleepStopsServeAndWakeStartsItAgain() async {
        let rig = Rig()
        await rig.host.enable()
        await rig.reach(.running(Self.endpoint(443)))
        #expect(rig.server.origins.value.last == "https://studio.test.ts.net")
        #expect(rig.assertions == 1 && rig.activities == 1)
        let stops = rig.serve.stops.value
        rig.system?(.willSleep)
        #expect(rig.host.state == .sleeping && rig.assertions == 0 && rig.activities == 0)
        await rig.eventually { rig.serve.stops.value > stops && rig.server.origins.value.last == .some(nil) }
        rig.system?(.displayDidWake)
        rig.serve.emit(.running(Self.endpoint(443)))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(rig.host.state == .sleeping && rig.server.origins.value.last == .some(nil), "A late state does not count")
        #expect(rig.serve.rechecks.value == 0)
        rig.system?(.didWake)
        #expect(rig.assertions == 1 && rig.activities == 1)
        await rig.reach(.running(Self.endpoint(443)))
        #expect(rig.server.starts.value == 1, "The loopback server stays up")
        await rig.eventually { rig.server.origins.value.last == "https://studio.test.ts.net" }

        rig.system?(.displayDidWake)
        await rig.eventually { rig.serve.rechecks.value == 1 }
        rig.system?(.network(isSatisfied: true))
        rig.system?(.network(isSatisfied: false))
        rig.system?(.network(isSatisfied: true))
        await rig.eventually { rig.serve.rechecks.value == 2 }

        rig.isOnAC = false
        rig.system?(.powerSourceChanged)
        #expect(rig.assertions == 0 && rig.activities == 1)
        await rig.host.disable(restarting: true)
        #expect(rig.host.state == .stopped && rig.activities == 0 && rig.system == nil)
        #expect(rig.server.stops.value == [true] && rig.server.origins.value.last == .some(nil))
    }

    @Test func anotherPortResolvesAConflict() async {
        let rig = Rig()
        rig.serve.answers.value[443] = .conflict(port: 443, alternatives: [8443, 8444])
        await rig.host.enable()
        await rig.reach(.tailscaleConflict(port: 443, alternatives: [8443, 8444]))
        #expect(rig.notices == [.tailscaleConflict] && rig.server.origins.value.last == .some(nil))
        await rig.host.selectPort(8443)
        await rig.reach(.running(Self.endpoint(8443)))
        #expect(rig.serve.ports.value == [nil, 8443])
        #expect(rig.server.origins.value.last == "https://studio.test.ts.net:8443")
        #expect(rig.host.effectiveSSHHost == "studio.test.ts.net")
        #expect(rig.makeHost().httpsPort == 8443, "The choice is saved")
        await rig.host.disable()
    }

    @Test func turningOffHoldsAfterARestartOfTheApp() async throws {
        let rig = Rig(), model = WorkspaceModel()
        rig.host.restoreOnLaunch(model: model)
        #expect(!rig.host.isEnabled, "Off until the user turns it on")
        await rig.host.enable()
        await rig.host.disable()
        // The launch setting of older versions no longer counts.
        let file = rig.folder.appendingPathComponent("config.json")
        var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(saved["active"] as? Bool == true)
        saved["autoEnable"] = false
        try JSONSerialization.data(withJSONObject: saved).write(to: file)
        let next = rig.makeHost()
        next.restoreOnLaunch(model: model)
        #expect(next.isEnabled)
        await next.turnOff()
        let last = rig.makeHost()
        last.restoreOnLaunch(model: model)
        #expect(!last.isEnabled)
    }

    @Test func pairingCodesFollowTheServerAndRevocationErrorsAreShown() async throws {
        let rig = Rig()
        await rig.host.mintPairingCode()
        #expect(rig.host.activePairCode == nil)
        await rig.host.enable()
        #expect(rig.isSocketOpen.value)
        let socket = try #require(rig.socket)
        let code = try #require(await socket.mint())
        #expect(rig.host.activePairCode?.code == code)
        await rig.host.clearPairingCode()
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await rig.auth.pairWeb(code: code, deviceName: "Safari") }

        await rig.host.mintPairingCode()
        let second = try #require(rig.host.activePairCode)
        let session = try await rig.auth.pairWeb(code: second.code, deviceName: "Safari")
        await rig.host.refreshSessions()
        #expect(rig.host.sessions.map(\.id) == [session.sessionId])
        #expect(rig.host.activePairCode == nil, "A used code is not shown")

        rig.refusesSave.value = true
        await rig.host.revokeSession(id: session.sessionId)
        #expect(rig.host.actionError != nil && rig.host.needsRevokeAll && rig.host.sessions.isEmpty)
        rig.refusesSave.value = false
        await rig.host.revokeAll()
        #expect(rig.host.actionError == nil && !rig.host.needsRevokeAll)

        await rig.host.disable()
        #expect(!rig.isSocketOpen.value)
        #expect(await socket.mint() == nil)
    }

    // MARK: content

    /// A shared project with `count` stored chats; the first one is open on the Mac.
    private func workspace(chats count: Int, in folder: URL) throws -> (model: WorkspaceModel, project: Project) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
        var project = Project(path: "/tmp/secret-root/app")
        project.name = "App"
        model.state.projects = [project]
        model.state.chats = (0..<count).map { index in
            var chat = Chat(id: "chat-\(index)", projectID: project.id, title: "Chat", model: "")
            chat.updated = Date(timeIntervalSince1970: 1_770_000_000 - Double(index))
            return chat
        }
        model.chatID = "chat-0"
        model.items = (0..<50).map { TranscriptItem(id: "m\($0)", kind: $0.isMultiple(of: 2) ? "user" : "assistant", text: "Text \($0)") }
        return (model, project)
    }
    private func temporaryFolder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("direct-content-" + UUID().uuidString) }

    @Test(.tags(.critical)) func theCloudSnapshotKeepsItsLimitsAndCarriesNoHostPaths() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 170, in: folder), projects: Set = [project.id.uuidString]
        let cloud = RemoteSnapshotProfile.supabase
        #expect(cloud.fullPreviewChatLimit == 20 && cloud.additionalLimit == 40 && cloud.fullPreviewMessages == 20 && cloud.additionalMessages == 4)
        let before = await model.remoteSnapshot(projects: projects)
        #expect(before.chats.count == 60 && before.chats.first?.messages.count == 20)
        let direct = await model.remoteSnapshot(projects: projects, profile: .direct)
        #expect(direct.chats.count == 160 && direct.chats.first?.messages.count == 40)
        #expect(model.remoteChatCache.count == 220, "Each profile keeps its own entries")
        #expect(await model.remoteSnapshot(projects: projects) == before)
        let text = String(decoding: try JSONEncoder().encode(before), as: UTF8.self)
        for word in ["secret-root", "cwd", "projectRoot", "sshHost", "sshUser"] { #expect(!text.contains(word), "\(word)") }
    }

    @Test func aRefusedHeartbeatIsNotUserActivity() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 1, in: folder), start = model.userActivityClock.lastActivityAt
        model.coordinatorAutomation.clock = { start.addingTimeInterval(3600) }
        let heartbeat = try RemoteCommand.presenceHeartbeat(owner: "o", device: UUID().uuidString, project: UUID().uuidString, chat: "chat-0", typing: false)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(heartbeat) }
        await #expect(throws: RemoteFailure.self) { try await model.executeDirectRemote(heartbeat) }
        #expect(heartbeat.isPresenceHeartbeat && model.userActivityClock.lastActivityAt == start)
        #expect(!RemoteCommand.setPinned(owner: "o", device: "d", project: project.id.uuidString, chat: "chat-0", enabled: true).isPresenceHeartbeat)
    }

    private final class FakeDictation: DictationSession, @unchecked Sendable {
        let events: AsyncStream<DictationEvent>, continuation: AsyncStream<DictationEvent>.Continuation, audio = Box(Data()), isCancelled = Box(false)
        init() { (events, continuation) = AsyncStream<DictationEvent>.makeStream() }
        func send(audio data: Data) { audio.update { $0 += data } }
        func finish() { continuation.yield(.transcript("done", final: true)); continuation.yield(.ended(nil)); continuation.finish() }
        func cancel() { isCancelled.value = true; continuation.finish() }
    }
    @MainActor private final class ContentRig {
        let sent = Box<[(DirectEventsPacket, Set<UUID>?)]>([]), device = UUID().uuidString.lowercased(), uploads: DirectAttachmentsHandler, dictation = FakeDictation()
        let content: DirectRemoteContent, peer = DirectEventsPeer(session: UUID(), connection: UUID())
        init(_ model: WorkspaceModel, _ folder: URL) {
            uploads = DirectAttachmentsHandler(root: folder.appendingPathComponent("uploads"))
            content = DirectRemoteContent(model: model, device: device, folder: folder, attachments: uploads,
                                          sshTarget: { .init(host: "studio", user: "me", hostPublicKey: "key") },
                                          dictation: { [dictation] in .success(dictation) }, send: { [sent] packet, tabs in sent.update { $0.append((packet, tabs)) } })
        }
        func packets(_ type: String, _ kind: String? = nil) -> [[String: String]] {
            sent.value.map(\.0).filter { $0.type == type && (kind == nil || $0.payload["kind"] == kind) }.map(\.payload)
        }
        func receive(_ type: String, _ payload: [String: String]) async {
            await content.receive(DirectEventsPacket(type: type, payload: payload.merging(["device": device]) { own, _ in own }), from: peer)
        }
        func eventually(_ location: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async {
            for _ in 0..<1000 { if await condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
            Issue.record("Not reached", sourceLocation: location)
        }
    }

    @Test(.tags(.critical)) func commandsRunOnceAndHostPathsStayInTheEnvelope() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 2, in: folder), rig = ContentRig(model, folder)
        let envelope = try #require(await rig.content.snapshot())
        #expect(envelope.projects[project.id.uuidString]?.projectRoot == project.path && envelope.chats["chat-1"]?.cwd == project.path)
        #expect(envelope.device.id == rig.device && envelope.sshUser == "me")
        #expect(!String(decoding: try JSONEncoder().encode(envelope.device), as: UTF8.self).contains("secret-root"))
        let revision = try #require(envelope.device.revision)
        #expect(await rig.content.changes(since: revision) == nil)

        let pin = RemoteCommand.setPinned(owner: "someone", device: rig.device, project: project.id.uuidString, chat: "chat-1", enabled: true)
        guard case .accepted(let row) = try await rig.content.submit(pin) else { Issue.record("not accepted"); return }
        #expect(row.owner == "direct:" + rig.device && row.status == "pending")
        guard case .duplicate = try await rig.content.submit(pin) else { Issue.record("ran twice"); return }
        await rig.eventually { await rig.content.command(pin.id)?.status == "submitted" }
        #expect(model.chat("chat-1")?.pinned == true)
        #expect(rig.packets("changed").contains(["entity": "command", "device": rig.device, "id": pin.id, "status": "submitted"]))
        #expect(await rig.content.changes(since: revision)?.chats.map(\.id).contains("chat-1") == true)

        var foreign = pin; foreign.id = UUID().uuidString; foreign.project = UUID().uuidString
        guard case .invalid = try await rig.content.submit(foreign) else { Issue.record("foreign project"); return }
        foreign.project = pin.project; foreign.device = UUID().uuidString
        guard case .invalid = try await rig.content.submit(foreign) else { Issue.record("foreign device"); return }
        let next = ContentRig(model, folder)
        #expect(await next.content.command(pin.id)?.status == "submitted", "Results survive a restart")
    }

    // MARK: dangerous actions

    /// The real server in-process in front of the real content, with one paired browser (stays offline under `--block-net`).
    @MainActor private final class WebRig {
        let content: ContentRig, server: DirectRemoteServer, auth: DirectRemoteAuth
        private let headers: [(String, String)]
        private static let host = "studio.test.ts.net"
        init(_ model: WorkspaceModel, _ folder: URL) async throws {
            content = ContentRig(model, folder)
            let stored = Box<Data?>(nil)
            auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { value, _ in stored.value = value }))
            server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: folder), attachments: content.uploads, lifecycle: DirectRemoteLifecycle())
            let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "Safari")
            await server.setPublicOrigin("https://\(Self.host)")
            await server.setBackend(content.content)
            headers = [("Cookie", "\(DirectRemoteProtocol.sessionCookieName)=\(web.sessionToken)"), (DirectRemoteProtocol.originTokenHeader, web.originToken)]
        }
        func request(_ method: String, _ path: String, body: Data? = nil, signedIn: Bool = true) async throws -> (status: Int, body: Data) {
            var requestHeaders = DirectHTTPHeaders()
            try requestHeaders.add("Host", Self.host)
            if signedIn {
                for (name, value) in headers { try requestHeaders.add(name, value) }
            }
            let answer = await server.respond(to: DirectHTTPRequest(method: method, target: path, headers: requestHeaders, body: body ?? Data()))
            #expect(answer.headers["Cache-Control"] == "no-store")
            return (answer.status, answer.body)
        }
        func confirm(_ action: DirectDangerousAction, _ target: String) async throws -> DirectConfirmResponse {
            let answer = try await request("POST", DirectRemoteProtocol.confirmActionPath, body: JSONEncoder().encode(DirectConfirmRequest(action: action.rawValue, target: target)))
            try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
            return try JSONDecoder().decode(DirectConfirmResponse.self, from: answer.body)
        }
        func execute(_ action: DirectDangerousAction, _ target: String, _ token: String?) async throws -> (status: Int, body: Data) {
            try await request("POST", DirectRemoteProtocol.executeActionPath,
                              body: JSONEncoder().encode(DirectExecuteActionRequest(action: action.rawValue, target: target, confirmationToken: token)))
        }
        /// The status and code of a refusal, which also has a text for the user.
        func refusal(_ answer: (status: Int, body: Data)) throws -> String {
            let error = try JSONDecoder().decode(DirectErrorResponse.self, from: answer.body)
            #expect(error.message?.isEmpty == false)
            return "\(answer.status) \(error.errorCode)"
        }
        func stop() async { content.content.stop(); await server.stop() }
    }
    /// The usual temporary folder is inside protected ones.
    private func openFolder() throws -> URL {
        let folder = URL(fileURLWithPath: "/tmp/direct-actions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("New/src"), withIntermediateDirectories: true)
        try Data("text".utf8).write(to: folder.appendingPathComponent("New/file.txt"))
        return folder
    }

    @Test(.tags(.critical)) func dangerousActionsNeedAWebSession() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 1, in: folder), rig = try await WebRig(model, folder)
        let body = try JSONEncoder().encode(DirectConfirmRequest(action: "delete_project", target: project.id.uuidString))
        for (method, path) in [("GET", DirectRemoteProtocol.foldersPath), ("POST", DirectRemoteProtocol.confirmActionPath), ("POST", DirectRemoteProtocol.executeActionPath)] {
            #expect(try await rig.request(method, path, body: method == "POST" ? body : nil, signedIn: false).status == 401, "\(path)")
            #expect(try await rig.request("DELETE", path).status == 405, "\(path)")
        }
        #expect(try await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: Data("{}".utf8)).status == 400)
        let unknown = try JSONEncoder().encode(DirectConfirmRequest(action: "format_disk", target: "/"))
        #expect(try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: unknown)) == "400 unknown_action")
        await rig.server.setBackend(nil)
        #expect(try rig.refusal(await rig.request("GET", DirectRemoteProtocol.foldersPath)) == "503 unavailable")
        #expect(model.state.visibleProjects.map(\.id) == [project.id])
        await rig.stop()
    }

    @Test(.tags(.critical)) func aConfirmedFolderBecomesAProjectAndLeavesAgain() async throws {
        let folder = temporaryFolder(), open = try openFolder()
        defer { for url in [folder, open] { try? FileManager.default.removeItem(at: url) } }
        let (model, first) = try workspace(chats: 1, in: folder), rig = try await WebRig(model, folder), path = open.path + "/New"
        model.projectID = first.id
        await rig.content.content.connected(rig.content.peer)
        let listed = try await rig.request("GET", DirectRemoteProtocol.foldersPath + "?path=" + open.path)
        let list = try JSONDecoder().decode(DirectFolderListResponse.self, from: listed.body)
        #expect(list.path == open.path && list.entries == [DirectFolderEntry(name: "New", path: path, canSelect: true, isAlreadyProject: false)])

        let adding = try await rig.confirm(.addProject, path + "/../New/")
        #expect(adding.target == path && adding.action == "add_project" && adding.title.contains("New") && adding.details?.contains { $0.contains(path) } == true)
        #expect(model.state.projects.count == 1, "A confirmation alone changes nothing")
        #expect(try rig.refusal(await rig.execute(.addProject, adding.target, nil)) == "403 confirmation_missing")
        #expect(try rig.refusal(await rig.execute(.addProject, open.path, adding.token)) == "403 confirmation_mismatch")
        #expect(try rig.refusal(await rig.execute(.deleteProject, adding.target, adding.token)) == "403 confirmation_mismatch")
        let added = try await rig.execute(.addProject, adding.target, adding.token)
        let id = try #require(JSONDecoder().decode(DirectExecuteActionResponse.self, from: added.body).projectId.flatMap(UUID.init(uuidString:)))
        #expect(added.status == 200 && model.project(id)?.path == path && model.project(id)?.accessPresets != nil && model.projectID == first.id)
        #expect(try rig.refusal(await rig.execute(.addProject, adding.target, adding.token)) == "403 confirmation_reused")
        await rig.content.eventually { rig.content.packets("changed").contains { $0["entity"] == "device" } }
        let again = try JSONEncoder().encode(DirectConfirmRequest(action: "add_project", target: path))
        #expect(try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: again)) == "409 already_project")

        var job = ManagedJob(); job.projectID = id
        model.jobLedger.jobs = [job]
        let deletion = try JSONEncoder().encode(DirectConfirmRequest(action: "delete_project", target: id.uuidString))
        #expect(try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: deletion)) == "409 project_has_jobs")
        model.jobLedger.jobs = []
        let deleting = try await rig.confirm(.deleteProject, id.uuidString)
        #expect(deleting.details?.contains { $0.contains(path) } == true)
        #expect(try await rig.execute(.deleteProject, deleting.target, deleting.token).status == 200)
        #expect(model.project(id)?.isRemoved == true && model.state.remoteProjectIDs == [first.id.uuidString])
        #expect(FileManager.default.fileExists(atPath: path + "/file.txt"), "The folder stays")
        #expect(try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: deletion)) == "404 project_not_found")
        await rig.stop()
    }

    @Test(.tags(.critical)) func aDeletedProjectArchivesItsChats() async throws {
        let fixture = try await CoordinatorAutomationFixture(), model = fixture.model, project = fixture.project, session = UUID()
        model.state.chats.removeAll { $0.id == "boss" }
        guard case .success(let confirmed) = await model.confirmDirectDangerousAction(.init(action: "delete_project", target: project.id.uuidString), sessionID: session) else {
            Issue.record("not confirmed"); return
        }
        #expect(confirmed.details?.contains { $0.contains("2") } == true)
        let result = await model.executeDirectDangerousAction(.init(action: "delete_project", target: confirmed.target, confirmationToken: confirmed.token), sessionID: session)
        #expect(result == .success(.init(ok: true, projectId: project.id.uuidString)))
        #expect(model.state.chats.count == 2 && model.state.chats.allSatisfy(\.isArchived) && model.project(project.id)?.isRemoved == true)
        #expect(FileManager.default.fileExists(atPath: project.path))
        await fixture.remove()
    }

    @Test(.tags(.critical)) func protectedFoldersAndOldConfirmationsAreRefused() async throws {
        let folder = temporaryFolder(), open = try openFolder()
        defer { for url in [folder, open] { try? FileManager.default.removeItem(at: url) } }
        let (model, _) = try workspace(chats: 1, in: folder), rig = try await WebRig(model, folder), link = open.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc"))
        for path in ["~", "/", "~/.ssh", "/System", Locations.root.path, link.path] {
            let body = try JSONEncoder().encode(DirectConfirmRequest(action: "add_project", target: path))
            #expect(try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: body)) == "403 protected_folder", "\(path)")
        }
        #expect(try rig.refusal(await rig.request("GET", DirectRemoteProtocol.foldersPath + "?path=~/.ssh")) == "403 protected_folder")

        let path = open.path + "/New"
        model.directConfirmationGate = DirectConfirmationGate(ttl: -1)
        let expired = try await rig.confirm(.addProject, path)
        #expect(try rig.refusal(await rig.execute(.addProject, path, expired.token)) == "403 confirmation_expired")
        model.directConfirmationGate = DirectConfirmationGate()
        // Another paired browser cannot use the confirmation, and a folder replaced by a link is another target.
        let confirmed = try await rig.confirm(.addProject, path)
        let stranger = await model.executeDirectDangerousAction(.init(action: "add_project", target: path, confirmationToken: confirmed.token), sessionID: UUID())
        guard case .failure(let error) = stranger else { Issue.record("another session"); return }
        #expect(error.errorCode == "confirmation_mismatch")
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/etc")
        #expect(try rig.refusal(await rig.execute(.addProject, path, confirmed.token)) == "403 confirmation_mismatch")
        #expect(model.state.projects.count == 1)
        await rig.stop()
    }

    @Test(.tags(.critical)) func commandsCannotRunDangerousActions() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 1, in: folder)
        #expect(DirectDangerousAction.allCases.map(\.rawValue) == [
            RemoteControl.addProject, RemoteControl.deleteProject, RemoteControl.launchPlanStepFullAccess, RemoteControl.widenProjectRole, RemoteControl.enableProjectAddOn,
            RemoteControl.addProjectFolder, RemoteControl.grantProjectFolderWrite, RemoteControl.enableProjectAccessPreset, RemoteControl.relocateProject,
            RemoteControl.runOverviewCardAction, RemoteControl.enableAutonomy, RemoteControl.clearAutonomyPause, RemoteControl.installWatchdog, RemoteControl.raiseProjectAutonomyMode,
            RemoteControl.confirmManualLive, RemoteControl.applySettingsProposal, RemoteControl.cancelOrphanTrain, RemoteControl.runNeedsNetworkStandard,
            RemoteControl.setAssistantMode, RemoteControl.setOfflineBacklogWorker, RemoteControl.setProjectDeliveryBoundary, RemoteControl.setAssistantProjectEnabled,
            RemoteControl.assistantRedoDecision])
        // These have a form that takes power away, so their commands are checked (`commandsAnswerTheAssistantAndOnlyTakePowerAway`,
        // `aProjectOpensToAutonomyOnlyAfterAConfirmation`).
        let checked: Set<DirectDangerousAction> = [.setAssistantMode, .setOfflineBacklogWorker, .setProjectDeliveryBoundary, .setAssistantProjectEnabled, .assistantRedoDecision]
        for action in DirectDangerousAction.allCases {
            var command = RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: "x", kind: RemoteCommand.controlKind)
            command.text = String(decoding: try JSONEncoder().encode(RemoteControl(action: action.rawValue, input: "/tmp", confirmed: true)), as: UTF8.self)
            if !checked.contains(action) { try command.validate() }
            for run in [model.executeRemote, model.executeDirectRemote] {
                do { _ = try await run(command); Issue.record("\(action) ran") } catch RemoteFailure.invalidCommand {}
            }
        }
        #expect(model.state.projects == [project])
    }

    // MARK: project settings

    private func refusalCode(_ rig: WebRig, _ action: DirectDangerousAction, _ target: DirectProjectActionTarget) async throws -> String {
        let body = try JSONEncoder().encode(DirectConfirmRequest(action: action.rawValue, target: target.target))
        return try rig.refusal(await rig.request("POST", DirectRemoteProtocol.confirmActionPath, body: body))
    }

    @Test(.tags(.critical)) func aProjectGetsWiderRightsOnlyAfterAConfirmation() async throws {
        let folder = temporaryFolder(), open = try openFolder()
        defer { for url in [folder, open] { try? FileManager.default.removeItem(at: url) } }
        let (model, original) = try workspace(chats: 1, in: folder), rig = try await WebRig(model, folder), id = original.id.uuidString, path = open.path + "/New"
        model.state.projects[0].chatRoleID = AgentRoleID.editor
        model.state.projects[0].sandboxCommands = ["make"]
        func project() -> Project { model.state.projects[0] }
        func run(_ action: DirectDangerousAction, _ target: DirectProjectActionTarget) async throws -> DirectConfirmResponse {
            let before = project(), confirmed = try await rig.confirm(action, target.target)
            #expect(project() == before, "A confirmation alone changes nothing")
            #expect(try await rig.execute(action, confirmed.target, confirmed.token).status == 200)
            return confirmed
        }

        // Reader ranks lower than Editor, but adds rights.
        let role = try await run(.widenProjectRole, .init(project: id.lowercased(), value: AgentRoleID.reader))
        #expect(role.target == DirectProjectActionTarget(project: id, value: AgentRoleID.reader).target && project().chatRoleID == AgentRoleID.reader)
        #expect(try await refusalCode(rig, .widenProjectRole, .init(project: id, value: AgentRoleID.reader)) == "409 already_set")
        for hidden in [AgentRoleID.autonomyFixWorker, "missing"] {
            #expect(try await refusalCode(rig, .widenProjectRole, .init(project: id, value: hidden)) == "400 invalid_target", "\(hidden)")
        }
        _ = try await run(.enableProjectAddOn, .init(project: id, value: "mail"))
        #expect(project().chatRoleAddOns == ["mail"])
        _ = try await run(.enableProjectAccessPreset, .init(project: id, value: "github"))
        #expect(project().accessPresets == ["github"] && project().sandboxCommands == ["make"] && project().grantOrigins?[GrantOrigin.presetKey("github")]?.source == "settings")

        // The confirmation fits only the folder and the access that the user saw.
        let reading = try await rig.confirm(.addProjectFolder, DirectProjectActionTarget(project: id, path: path + "/").target)
        #expect(reading.target == DirectProjectActionTarget(project: id, path: path, writable: false).target && reading.details?.contains { $0.contains(path) } == true)
        for other in [DirectProjectActionTarget(project: id, path: path, writable: true), .init(project: id, path: open.path, writable: false), .init(project: UUID().uuidString, path: path, writable: false)] {
            #expect(try rig.refusal(await rig.execute(.addProjectFolder, other.target, reading.token)) == "403 confirmation_mismatch")
        }
        #expect(try await rig.execute(.addProjectFolder, reading.target, reading.token).status == 200)
        #expect(project().extraRoots == [.init(path: path, writable: false)])
        #expect(try await refusalCode(rig, .addProjectFolder, .init(project: id, path: path, writable: true)) == "409 already_added")
        _ = try await run(.grantProjectFolderWrite, .init(project: id, path: path))
        #expect(project().extraRoots == [.init(path: path, writable: true)])
        #expect(try await refusalCode(rig, .grantProjectFolderWrite, .init(project: id, path: path)) == "409 already_set")
        #expect(try await refusalCode(rig, .grantProjectFolderWrite, .init(project: id, path: open.path)) == "404 folder_not_added")
        for action in [DirectDangerousAction.addProjectFolder, .grantProjectFolderWrite, .relocateProject] {
            for protected in ["~", "/", "~/.ssh", Locations.root.path] {
                #expect(try await refusalCode(rig, action, .init(project: id, path: protected)) == "403 protected_folder", "\(action) \(protected)")
            }
        }
        await rig.stop()
    }

    @Test(.tags(.critical)) func aProjectOpensToAutonomyOnlyAfterAConfirmation() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, original) = try workspace(chats: 1, in: folder), rig = try await WebRig(model, folder), id = original.id.uuidString
        let boundaryColumn = RemoteControl.setProjectDeliveryBoundaryPrefix + id.lowercased(), assistantColumn = RemoteControl.setAssistantProjectEnabledPrefix + id.lowercased()
        func command(_ control: RemoteControl, _ column: String) throws -> RemoteCommand {
            var command = RemoteCommand(owner: "o", device: "d", project: id, chat: column, kind: RemoteCommand.controlKind)
            command.text = String(decoding: try JSONEncoder().encode(control), as: UTF8.self)
            return command
        }
        func boundary(_ value: String?) -> RemoteControl { .init(action: RemoteControl.setProjectDeliveryBoundary, deliveryBoundary: value) }
        func assistant(_ enabled: Bool?) -> RemoteControl { .init(action: RemoteControl.setAssistantProjectEnabled, enabled: enabled) }
        for (control, column) in [(boundary(nil), boundaryColumn), (boundary("partner"), boundaryColumn), (boundary("client"), assistantColumn), (assistant(nil), assistantColumn), (assistant(false), boundaryColumn)] {
            #expect(throws: RemoteFailure.self) { try command(control, column).validate() }
        }
        func project() -> Project { model.state.projects[0] }
        func isEnabled() -> Bool { model.state.resolvedAssistantEnabledProjects.contains(original.id) }
        func published() async -> String? { await model.remoteSnapshot(projects: [id]).projects.first?.deliveryBoundary }
        #expect(await published() == "own")

        for (index, run) in [model.executeRemote, model.executeDirectRemote].enumerated() {
            func isRefused(_ control: RemoteControl, _ column: String) async throws {
                let command = try command(control, column)
                try command.validate()
                do { _ = try await run(command); Issue.record("\(control.action) ran") } catch RemoteFailure.invalidCommand {}
            }
            let narrow = try command(boundary("client"), boundaryColumn)
            try narrow.validate()
            _ = try await run(narrow)
            #expect(await published() == "client" && project().deliveryBoundary == .client)
            try await isRefused(boundary("own"), boundaryColumn)
            #expect(project().resolvedDeliveryBoundary == .client, "A command never widens")
            let own = DirectProjectActionTarget(project: id, value: "own"), on = DirectProjectActionTarget(project: id, value: "true")
            for value in ["client", "partner"] { #expect(try await refusalCode(rig, .setProjectDeliveryBoundary, .init(project: id, value: value)) == "400 invalid_target", "\(value)") }
            let widened = try await rig.confirm(.setProjectDeliveryBoundary, DirectProjectActionTarget(project: id.lowercased(), value: "own").target)
            #expect(widened.target == own.target && widened.details?.contains { $0.contains("App") } == true && project().resolvedDeliveryBoundary == .client)
            #expect(try await rig.execute(.setProjectDeliveryBoundary, own.target, nil).status == 403)
            #expect(try await rig.execute(.setProjectDeliveryBoundary, own.target, widened.token).status == 200)
            #expect(project().resolvedDeliveryBoundary == .own)
            #expect(try await refusalCode(rig, .setProjectDeliveryBoundary, own) == "409 already_set")

            try await isRefused(assistant(true), assistantColumn)
            #expect(!isEnabled())
            #expect(try await refusalCode(rig, .setAssistantProjectEnabled, .init(project: id, value: "false")) == "400 invalid_target")
            let enabling = try await rig.confirm(.setAssistantProjectEnabled, on.target)
            #expect(!isEnabled(), "A confirmation alone changes nothing")
            // A token fits only its own action.
            #expect(try await rig.execute(.setProjectDeliveryBoundary, on.target, enabling.token).status == 403)
            let again = try await rig.confirm(.setAssistantProjectEnabled, on.target)
            #expect(try await rig.execute(.setAssistantProjectEnabled, on.target, again.token).status == 200)
            #expect(isEnabled())
            #expect(try await refusalCode(rig, .setAssistantProjectEnabled, on) == "409 already_set")
            _ = try await run(try command(assistant(false), assistantColumn))
            #expect(!isEnabled() && model.state.projects.count == 1, "\(index)")
        }

        model.state.projects[0].removed = true
        for (control, column) in [(boundary("client"), boundaryColumn), (assistant(false), assistantColumn)] {
            await #expect(throws: RemoteFailure.self, "A removed project") { try await model.executeRemote(command(control, column)) }
        }
        await rig.stop()
    }

    @Test(.tags(.critical)) func aTaskThatNeedsTheNetworkGetsTheStandardRoleOnlyAfterAConfirmation() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _) = try workspace(chats: 0, in: folder), executor = model.autonomyBacklogExecutor, ledger = model.autonomyIntake.ledger
        let repository = folder.appendingPathComponent("Shop"), file = repository.appendingPathComponent("BACKLOG.md")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try Data("- [ ] **Fix** [ready] — text\n- [ ] **Two** [ready] — text\n".utf8).write(to: file)
        var project = Project(path: repository.path)
        project.chatRoleID = AgentRoleID.developer; project.autonomyMode = .branchOnly; project.allowOfflineBacklogWorker = true
        model.state.projects = [project, Project(path: "/tmp/secret-root/other")]
        model.state.coordinatorAutonomyEnabled = true; model.state.coordinatorLaunchMandateEnabled = true
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../ChatDirectoryRuntime/backlog.py").standardizedFileURL
        let snapshot = try await BacklogHostReader(script: script).list(project: project, hub: nil)
        model.autonomyBacklogGrooming.listOverride = { _ in snapshot }
        executor.bootSettleDelay = .zero; executor.safetyInterval = .seconds(3600); executor.hostProjectID = { nil }; executor.heavyTasks = { 0 }; executor.remoteMain = { _ in .unreachable("test") }
        var runs: [AutonomyBacklogRun] = []
        for (title, reason) in [("Fix", AutonomyBacklogQuarantineReason.needsNetwork), ("Two", .attemptsSpent)] {
            let item = try #require(snapshot.items.first { $0.title == title })
            try await ledger.upsertBacklogWorkItem(.init(itemKey: item.itemKey, projectID: project.id, source: item.source, section: item.section, title: title, contentHash: item.contentHash,
                                                         backlogStatus: .ready, statusProvenance: .userUI, spec: .init(summary: "Do it", predictedFiles: ["A.swift"]), updatedAt: Date()))
            var run = AutonomyBacklogRun(itemKey: item.itemKey, projectID: project.id, contentHash: item.contentHash, state: .quarantined, baseBranch: "main", baseSHA: "a", createdAt: Date())
            run.quarantineReason = reason
            #expect(try await ledger.claimBacklogRun(run) == .claimed)
            runs.append(run)
        }
        executor.start()
        for _ in 0..<1000 where !executor.isReady { try await Task.sleep(for: .milliseconds(5)) }
        let rig = try await WebRig(model, folder), id = project.id.uuidString, stopped = runs[0].runID.uuidString, action = DirectDangerousAction.runNeedsNetworkStandard

        #expect(try await refusalCode(rig, action, .init(project: id, value: runs[1].runID.uuidString)) == "409 needs_network_unavailable")
        #expect(try await refusalCode(rig, action, .init(project: id, value: UUID().uuidString)) == "409 needs_network_unavailable")
        #expect(try await refusalCode(rig, action, .init(project: model.state.projects[1].id.uuidString, value: stopped)) == "409 needs_network_unavailable")
        #expect(try await refusalCode(rig, action, .init(project: id, value: "x")) == "400 invalid_target")
        let confirmed = try await rig.confirm(action, DirectProjectActionTarget(project: id.lowercased(), value: stopped).target)
        #expect(confirmed.target == DirectProjectActionTarget(project: id, value: stopped).target && confirmed.details?.contains { $0.contains(project.name) } == true)
        #expect(executor.run(runs[0].runID)?.quarantineReason == .needsNetwork, "A confirmation alone changes nothing")
        #expect(try await rig.execute(action, confirmed.target, nil).status == 403)
        let answer = try await rig.execute(action, confirmed.target, confirmed.token)
        #expect(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        let next = try #require(executor.runs.first { $0.itemKey == runs[0].itemKey })
        #expect(next.runID != runs[0].runID && next.useStandardRoleOverride == true)
        #expect(try await refusalCode(rig, action, .init(project: id, value: stopped)) == "409 needs_network_unavailable")
        await executor.stop()
        await rig.stop()
    }

    @Test(.tags(.critical)) func aConfirmedProjectMovesOrJoinsAnother() async throws {
        let folder = temporaryFolder(), open = try openFolder()
        defer { for url in [folder, open] { try? FileManager.default.removeItem(at: url) } }
        let (model, original) = try workspace(chats: 0, in: folder), rig = try await WebRig(model, folder), id = original.id.uuidString, path = open.path + "/New"
        let target = DirectProjectActionTarget(project: id, path: path)
        var chat = Chat(id: "busy", projectID: original.id, title: "Busy chat", model: "")
        chat.updated = Date()
        model.state.chats = [chat]
        model.runs["busy"] = ChatRunState(running: true)
        #expect(try await refusalCode(rig, .relocateProject, target) == "409 project_busy")
        model.runs["busy"] = nil; model.state.chats = []

        let moving = try await rig.confirm(.relocateProject, target.target)
        // Another project took the folder after the confirmation: moving would now merge them.
        let other = Project(path: path)
        model.state.projects.append(other)
        #expect(try rig.refusal(await rig.execute(.relocateProject, moving.target, moving.token)) == "403 confirmation_mismatch")
        model.state.projects.removeLast()
        #expect(try await rig.execute(.relocateProject, moving.target, moving.token).status == 200)
        #expect(model.project(original.id)?.path == path)
        #expect(try await refusalCode(rig, .relocateProject, target) == "409 already_set")

        let home = Project(path: open.path)
        model.state.projects.append(home)
        let merging = try await rig.confirm(.relocateProject, DirectProjectActionTarget(project: id, path: open.path).target)
        #expect(merging.effect.contains(home.name))
        let merged = try await rig.execute(.relocateProject, merging.target, merging.token)
        #expect(try JSONDecoder().decode(DirectExecuteActionResponse.self, from: merged.body).projectId == home.id.uuidString)
        #expect(model.state.projects.map(\.id) == [home.id])
        await rig.stop()
    }

    @Test(.tags(.critical)) func commandsOnlyNarrowAProjectOnBothTransports() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, original) = try workspace(chats: 1, in: folder), id = original.id.uuidString
        for run in [model.executeRemote, model.executeDirectRemote] {
            var start = original
            start.chatRoleID = AgentRoleID.fullOperator; start.chatRoleAddOns = ["mail", "userChrome"]; start.accessPresets = ["github", "node"]
            start.extraRoots = [.init(path: "/tmp/secret-extra", writable: true), .init(path: "/tmp/secret-other", writable: false)]
            model.state.projects = [start]
            func narrow(_ operation: String, _ value: String) async throws {
                let command = try RemoteCommand.narrowProjectAccess(owner: "o", device: "d", project: id, operation: operation, value: value)
                try command.validate()
                _ = try await run(command)
            }
            func isRefused(_ operation: String, _ value: String) async throws {
                let before = model.state.projects
                do { try await narrow(operation, value); Issue.record("\(operation) \(value) ran") } catch RemoteFailure.invalidCommand {}
                #expect(model.state.projects == before, "\(operation) \(value)")
            }
            try await narrow("role", AgentRoleID.developer)
            for wider in [AgentRoleID.fullOperator, AgentRoleID.routineOperator, AgentRoleID.reader, AgentRoleID.developer, AgentRoleID.autonomyFixWorker, "missing"] {
                try await isRefused("role", wider)
            }
            try await narrow("role", AgentRoleID.editor)
            try await isRefused("role", AgentRoleID.reader)
            try await narrow("remove_add_on", "mail")
            try await isRefused("remove_add_on", "mail")
            try await narrow("remove_access_preset", "github")
            try await isRefused("remove_access_preset", "docker")
            try await narrow("folder_read_only", "/tmp/secret-extra")
            try await isRefused("folder_read_only", "/tmp/secret-other")
            try await narrow("remove_folder", "/tmp/secret-other")
            try await isRefused("remove_folder", "/tmp/new")
            let project = model.state.projects[0]
            #expect(project.chatRoleID == AgentRoleID.editor && project.chatRoleAddOns == ["userChrome"] && project.accessPresets == ["node"])
            #expect(project.extraRoots == [.init(path: "/tmp/secret-extra", writable: false)])
        }
        #expect(throws: RemoteFailure.self) { try RemoteCommand.narrowProjectAccess(owner: "o", device: "d", project: id, operation: "add_folder", value: "/tmp").validate() }
        #expect(throws: RemoteFailure.self) { try RemoteCommand.narrowProjectAccess(owner: "o", device: "d", project: id, operation: "role", value: "").validate() }
    }

    @Test(.tags(.critical)) func folderChangesReachTheDeltaButNotTheCloud() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 1, in: folder), rig = ContentRig(model, folder), id = project.id.uuidString
        model.state.projects[0].chatRoleID = AgentRoleID.developer
        model.state.projects[0].accessPresets = ["node"]
        let envelope = try #require(await rig.content.snapshot()), revision = try #require(envelope.device.revision)
        #expect(envelope.projects[id] == DirectProjectMeta(projectRoot: project.path))
        let shared = try #require(envelope.device.snapshot.projects.first)
        #expect(shared.accessPresets == ["node"] && shared.narrowerProjectRoles == [AgentRoleID.editor] && shared.accessPresetCatalog?.map(\.id) == AccessPresetCatalog.all.map(\.id))

        model.state.projects[0].extraRoots = [.init(path: "/tmp/secret-extra", writable: true)]
        await rig.eventually { await rig.content.changes(since: revision) != nil }
        let delta = try #require(await rig.content.changes(since: revision))
        #expect(delta.projects?[id] == DirectProjectMeta(projectRoot: project.path, extraRoots: [.init(path: "/tmp/secret-extra", writable: true)]))
        #expect(!String(decoding: try JSONEncoder().encode(delta.device), as: UTF8.self).contains("secret-"))

        let next = try #require(delta.device.revision)
        model.state.chats[0].title = "Renamed"
        await rig.eventually { await rig.content.changes(since: next) != nil }
        #expect(await rig.content.changes(since: next)?.projects == nil, "The client already has the folders")
        let cloud = String(decoding: try JSONEncoder().encode(await model.remoteSnapshot(projects: [id])), as: UTF8.self)
        for word in ["secret-", "\"extraRoots\"", "projectRoot"] { #expect(!cloud.contains(word), "\(word)") }
    }

    /// A workspace whose project has the `node` set, with the request of `chat-0` in the inbox.
    @MainActor private final class ProposalRig {
        let model: WorkspaceModel, project: Project, file: URL
        init(_ model: WorkspaceModel, _ folder: URL) throws {
            model.state.projects[0].accessPresets = ["node"]
            project = model.state.projects[0]
            self.model = model
            let inbox = folder.appendingPathComponent("proposals", isDirectory: true)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            model.settingsProposalDirectory = inbox
            file = inbox.appendingPathComponent("request.json")
        }
        func write(reason: String = "Build", _ edit: (inout SettingsProposal.Change) -> Void) throws {
            var change = SettingsProposal.Change(project: project.path)
            edit(&change)
            try JSONEncoder().encode(SettingsProposal(chat: "chat-0", reason: reason, changes: [change])).write(to: file)
        }
        func payload() async throws -> RemoteSettingsProposalPayload {
            let chats = await model.remoteSnapshot(projects: [project.id.uuidString]).chats
            return try #require(chats.first { $0.id == "chat-0" }?.approvals.first?.settingsProposal)
        }
        func decide(_ kind: String, _ handle: String) async throws -> String {
            try await model.executeRemote(RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: "chat-0", kind: kind,
                                                        text: kind == "allow" ? RemoteCommand.projectSettingsDecision : "", approval: handle))
        }
        var presets: [String] { model.state.projects[0].accessPresets ?? [] }
        var isPending: Bool { FileManager.default.fileExists(atPath: file.path) }
        var continuations: Int { model.queuedMessages.count { $0.threadID == "chat-0" } }
    }

    @Test(.tags(.critical)) func aSettingsRequestThatNarrowsAccessNeedsNoConfirmation() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = try ProposalRig(workspace(chats: 1, in: folder).model, folder)
        rig.model.state.chats[0].nativeSession = AgentSessionReference(connection: .appClaude, nativeID: "s")
        try rig.write { $0.removePresets = ["node"] }
        let card = try await rig.payload()
        #expect(card.risk == "safe" && !card.directRequired)
        #expect(try await rig.decide("allow", card.handle) == "submitted")
        #expect(rig.presets.isEmpty && !rig.isPending && rig.continuations == 1)
        await #expect(throws: RemoteFailure.self) { try await rig.decide("allow", card.handle) }
    }

    @Test(.tags(.critical)) func aSettingsRequestThatWidensAccessIsAppliedOnlyAfterItsConfirmation() async throws {
        let folder = temporaryFolder(), session = UUID(), action = DirectDangerousAction.applySettingsProposal.rawValue
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = try ProposalRig(workspace(chats: 1, in: folder).model, folder), model = rig.model
        model.state.chats[0].nativeSession = AgentSessionReference(connection: .appClaude, nativeID: "s")
        func target(_ card: RemoteSettingsProposalPayload, digest: String? = nil) -> String {
            DirectSettingsProposalTarget(chat: "chat-0", handle: card.handle.lowercased(), digest: digest ?? card.digest.uppercased()).target
        }
        func confirm(_ target: String) async -> Result<DirectConfirmResponse, DirectActionError> {
            await model.confirmDirectDangerousAction(.init(action: action, target: target), sessionID: session)
        }
        func execute(_ target: String, _ token: String?, session other: UUID? = nil) async -> Result<DirectExecuteActionResponse, DirectActionError> {
            await model.executeDirectDangerousAction(.init(action: action, target: target, confirmationToken: token), sessionID: other ?? session)
        }
        func code<T>(_ result: Result<T, DirectActionError>) -> String? {
            if case .failure(let error) = result { "\(error.status) \(error.errorCode)" } else { nil }
        }

        try rig.write { $0.addPresets = ["swift"] }
        let card = try await rig.payload()
        #expect(card.risk == "boundary" && card.directRequired)
        for run in [model.executeRemote, model.executeDirectRemote] {
            let allow = RemoteCommand(owner: "o", device: "d", project: rig.project.id.uuidString, chat: "chat-0", kind: "allow",
                                      text: RemoteCommand.projectSettingsDecision, approval: card.handle)
            do { _ = try await run(allow); Issue.record("Applied without a confirmation") } catch RemoteFailure.invalidCommand {}
        }
        #expect(rig.presets == ["node"] && rig.isPending && rig.continuations == 0)
        #expect(try await rig.payload() == card, "The refusal keeps the request")

        #expect(code(await confirm("nonsense")) == "400 invalid_target")
        #expect(code(await confirm(target(card, digest: "00"))) == "409 proposal_changed")
        let stale = try await confirm(target(card)).get()
        #expect(stale.target == DirectSettingsProposalTarget(chat: "chat-0", handle: card.handle, digest: card.digest).target)
        #expect(stale.details?.contains { $0.contains("Build") } == true && stale.details?.contains { $0.contains(" → ") } == true)
        #expect(code(await execute(stale.target, nil)) == "403 confirmation_missing")
        #expect(code(await execute(stale.target, stale.token, session: UUID())) == "403 confirmation_mismatch")
        #expect(code(await execute(target(card, digest: "00"), stale.token)) == "403 confirmation_mismatch")
        // The agent rewrites the request after the confirmation.
        try rig.write(reason: "Other") { $0.addPresets = ["swift", "github"] }
        #expect(code(await execute(stale.target, stale.token)) == "404 proposal_not_found")
        #expect(rig.presets == ["node"] && rig.isPending)

        let next = try await rig.payload()
        #expect(next.handle != card.handle && next.digest != card.digest)
        #expect(code(await confirm(target(card))) == "404 proposal_not_found")
        let confirmed = try await confirm(target(next)).get()
        let applied = try await execute(target(next), confirmed.token).get()
        #expect(applied == .init(ok: true, projectId: rig.project.id.uuidString, chatId: "chat-0"))
        #expect(Set(rig.presets) == ["node", "swift", "github"] && !rig.isPending && rig.continuations == 1)
        #expect(code(await execute(confirmed.target, confirmed.token)) == "403 confirmation_reused")

        try rig.write { $0.addPresets = ["swift", "unknown", "docker"] }
        #expect(code(await confirm(target(try await rig.payload()))) == "409 proposal_not_applicable")
        try rig.write { $0.addPresets = ["docker"] }
        #expect(try await rig.decide("deny", rig.payload().handle) == "submitted")
        #expect(!rig.presets.contains("docker") && !rig.isPending && rig.continuations == 2)
    }

    @Test(.tags(.critical)) func theSnapshotSummarizesSettingsWithoutSecretsAndKeepsFoldersOffTheCloud() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _) = try workspace(chats: 1, in: folder)
        model.state.sharedRoots = [.init(path: "/tmp/host-shared", writable: true)]
        model.state.backlogHub = BacklogHubConfig(hubPath: "/tmp/host-hub", backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
        model.state.mailAccount = MailAccountConfig(enabled: true, email: "secret-mail@example.com")
        model.state.projects[0].sshTargets = [.init(host: "h.example.com", user: "ci", keyName: "secret_key")]
        model.state.projects[0].extraRoots = [.init(path: "/tmp/host-extra", writable: false)]
        model.state.projects[0].mcpServers = ["zeta": "secret-fingerprint", "alpha": "secret-other"]
        model.state.projects[0].keychainItems = [.init(service: "deploy", account: "ci")]
        model.state.projects[0].autonomyVerifyCommand = "API_KEY=secret-value npm test"
        model.state.projects[0].chatModels = ["codex": .init(model: "m", effort: "high"), "claudeCode": .init()]
        model.state.projects[0].memoryScope = .shared("team")
        var other = Project(path: "/tmp/host-other"); other.name = "Other"
        model.state.projects.append(other)
        let ids = Set(model.state.projects.map(\.id.uuidString))

        let cloud = await model.remoteSnapshot(projects: ids), direct = await model.remoteSnapshot(projects: ids, profile: .direct)
        let app = try #require(direct.projects[0].appSettings), cloudApp = try #require(cloud.projects[0].appSettings)
        let hubPath = try #require(model.state.backlogHub?.hubPath)
        #expect(app.sharedRoots?.count == 1 && app.sharedRoots?[0].writable == true && app.backlogHubPath == hubPath)
        #expect(cloudApp.sharedRoots == nil && cloudApp.backlogHubPath == nil)
        for value in [app, cloudApp] {
            #expect(value.sharedRootsCount == 1 && value.backlogHubConfigured && value.backlogHubFile == "wiki/backlog.md" && value.backlogHubInbox == "inbox")
            #expect(value.codingWorker == .init(model.state.resolvedCodingWorker) && value.autonomySelfHealing == "off" && value.autoArchive.timeoutMinutes == 20)
        }
        #expect(cloud.projects[1].appSettings == nil)
        let plain = try #require(cloud.projects[1].projectSettings)
        #expect(plain.extraRootsCount == 0 && plain.memoryScope == "isolated" && plain.chatModels == nil && plain.codingWorker == nil && plain.mcpServers == nil)

        let settings = try #require(cloud.projects[0].projectSettings)
        #expect(direct.projects[0].projectSettings == settings)
        #expect(settings.mcpServers == ["alpha", "zeta"] && settings.keychainItems == [.init(service: "deploy", account: "ci")] && settings.extraRootsCount == 1)
        #expect(settings.chatModels == ["codex": .init(model: "m", effort: "high")] && settings.memoryScope == "shared:team")
        #expect(settings.autonomyVerifyCommand?.hasSuffix("npm test") == true)
        for (snapshot, words) in [(cloud, ["secret", "host-"]), (direct, ["secret"])] {
            let projects = String(decoding: try JSONEncoder().encode(snapshot.projects), as: UTF8.self)
            for word in words { #expect(!projects.contains(word), "\(word)") }
        }
    }

    @Test(.tags(.critical)) func aBlockedPlanStepIsLaunchedOnlyAfterItsConfirmation() async throws {
        let fixture = try await CoordinatorPlanFixture(), model = fixture.model, session = UUID()
        _ = try fixture.addSecrets()
        let (plan, chat) = try await fixture.narrowStep()
        func confirm() async throws -> DirectConfirmResponse {
            try await model.confirmDirectDangerousAction(.init(action: "launch_plan_step_full_access", target: plan.id), sessionID: session).get()
        }
        func execute(_ token: String?) async -> Result<DirectExecuteActionResponse, DirectActionError> {
            await model.executeDirectDangerousAction(.init(action: "launch_plan_step_full_access", target: plan.id, confirmationToken: token), sessionID: session)
        }
        func code(_ result: Result<DirectExecuteActionResponse, DirectActionError>) -> String? { if case .failure(let error) = result { error.errorCode } else { nil } }
        await #expect(throws: DirectActionError.self) { try await confirm() }
        await fixture.refuse(chat, reason: "secretEnvFile", target: ".env")
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: .completed, hasError: false, wasStopped: false, turnID: "t1")
        #expect(fixture.control(plan).pausedReason == .narrowAccessBlocked)

        let stale = try await confirm()
        #expect(stale.title.contains("One") && stale.details?.contains { $0.contains("Rework") } == true)
        #expect(code(await execute(nil)) == "confirmation_missing")
        // The step the user confirmed is not the one in the plan now.
        var changed = try fixture.load(plan)
        changed.steps[0].prompt = "Something else"
        try fixture.write(changed)
        #expect(code(await execute(stale.token)) == "confirmation_mismatch")
        #expect(fixture.control(plan).pausedReason == .narrowAccessBlocked)

        let token = try await confirm().token, launched = try await execute(token).get()
        #expect(launched.ok && launched.projectId == fixture.base.project.id.uuidString)
        let started = try #require(launched.chatId.flatMap(model.chat))
        #expect(started.id != chat.id && started.roleID == nil && started.handoffPlanRef?.stepID == plan.steps[0].id)
        #expect(code(await execute(token)) != nil)
        await #expect(throws: DirectActionError.self) { try await confirm() }
        await fixture.base.remove()
    }

    @Test(.tags(.critical)) func aMacOnlyCardActionRunsOnlyAfterItsConfirmation() async throws {
        let folder = temporaryFolder(), session = UUID(), file = folder.appendingPathComponent("App/runtime/overview.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/overview/overview-v1.json")
        let text = try String(contentsOf: example, encoding: .utf8).replacingOccurrences(of: "2026-12-26T11:20:00+01:00", with: "2099-12-26T11:20:00+01:00")
            .replacingOccurrences(of: #""handler": "script", "confirm": true"#, with: #""handler": "script", "confirm": true, "requires": "mac""#)
        try Data(text.utf8).write(to: file)
        let (model, _) = try workspace(chats: 0, in: folder)
        var project = Project(path: folder.appendingPathComponent("App").path)
        project.overview = OverviewModule(enabled: true)
        model.state.projects = [project]
        model.overviewActions.runScript = { _, _, _ in .succeeded }
        model.projectOverviews.start(model: model)
        await model.projectOverviews.reread()
        let cards = try #require(model.projectOverviews.snapshots[project.id]?.cards), id = project.id.uuidString
        func target(_ card: Int, _ action: String, digest: String? = nil, text: String? = nil) -> DirectOverviewCardActionTarget {
            .init(projectID: id.lowercased(), cardID: cards[card].id, actionID: action, digest: digest ?? cards[card].digest, inputText: text, bodyVisible: true)
        }
        func confirm(_ target: DirectOverviewCardActionTarget) async -> Result<DirectConfirmResponse, DirectActionError> {
            await model.confirmDirectDangerousAction(.init(action: "run_overview_card_action", target: target.target), sessionID: session)
        }
        func execute(_ target: String, _ token: String?) async -> Result<DirectExecuteActionResponse, DirectActionError> {
            await model.executeDirectDangerousAction(.init(action: "run_overview_card_action", target: target, confirmationToken: token), sessionID: session)
        }
        func code<T>(_ result: Result<T, DirectActionError>) -> String? { if case .failure(let error) = result { error.errorCode } else { nil } }

        #expect(code(await confirm(target(1, "assist_open"))) == "needs_mac", "Chrome on the Mac belongs to the user there")
        #expect(code(await confirm(target(0, "dismiss", digest: "old"))) == "card_changed")
        #expect(code(await confirm(target(0, "dismiss", text: "x"))) == "invalid_input")
        #expect(code(await confirm(target(0, "send_reply", text: "Hi"))) == "card_action_unavailable", "An ordinary action has its own command")
        let cloud = try RemoteCommand.cardAction(owner: "o", device: "d", project: id, card: cards[0].id, action: "dismiss", digest: cards[0].digest, input: nil, bodyLoaded: true)
        for run in [model.executeRemote, model.executeDirectRemote] {
            await #expect(throws: RemoteFailure.self) { _ = try await run(cloud) }
        }
        let confirmed = try await confirm(target(0, "dismiss")).get()
        #expect(confirmed.title.contains("Do not reply") && confirmed.details?.contains { $0.contains(cards[0].title) } == true)
        #expect(code(await execute(confirmed.target, nil)) == "confirmation_missing")
        #expect(code(await execute(target(2, "pick_slot").target, confirmed.token)) == "confirmation_mismatch" && model.overviewActions.records.isEmpty)
        let token = try await confirm(target(0, "dismiss")).get().token
        #expect(try await execute(confirmed.target, token).get().ok)
        #expect(model.overviewActions.records.first?.cardID == cards[0].id && model.overviewActions.records.first?.remote == true)
        #expect(code(await execute(confirmed.target, token)) != nil && model.overviewActions.records.count == 1)
    }

    @Test func aTabLoadsPagesOfLongRequestsAndTheQueue() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 1, in: folder), rig = ContentRig(model, folder), phone = UUID().uuidString
        let session = AgentSessionReference(connection: .originalCodex, nativeID: "n")
        func ask(_ kind: AgentInteraction.Kind) -> String {
            let interaction = AgentInteraction(id: UUID(), session: session, turn: "t", kind: kind, reason: nil, details: "ls")
            model.pending.append(PendingAction(interaction: interaction, threadID: "chat-0"))
            return interaction.id.uuidString
        }
        let approval = ask(.approval(canAllow: true)), form = ask(.questions([.init(id: "q", text: "Which?", options: [], secret: false, required: true)]))
        model.state.queuedMessages = [QueuedMessage(id: "q", threadID: "chat-0", projectID: project.id, text: "Next", model: "", effort: "")]
        await rig.content.connected(rig.peer)
        for fields in [["kind": "approval_detail", "approval": approval], ["kind": "interaction_detail", "interaction": form], ["kind": "queue_list"]] {
            await rig.receive("live", fields.merging(["chat": "chat-0", "phone": phone, "req": "r"]) { $1 })
        }
        await rig.eventually { MobileRemoteHost.chatDetailKinds.allSatisfy { !rig.packets("live", $0).isEmpty } }
        #expect(rig.packets("live", "approval_detail").first?["data"]?.contains(RemoteQueuedMessage.textHash("ls")) == true)
        #expect(rig.packets("live", "interaction_detail").first?["data"]?.contains("Which?") == true)
        #expect(rig.packets("live", "queue_list").first?["data"]?.contains("Next") == true)
        rig.content.stop()
    }

    @Test func attachmentsReachTheCommandFolder() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, project) = try workspace(chats: 1, in: folder), id = UUID(), inbox = RemoteAttachmentInbox.folder(project: project.id, chat: "chat-0")
        defer { try? FileManager.default.removeItem(at: inbox) }
        var command = RemoteCommand(owner: "o", device: "d", project: project.id.uuidString, chat: "chat-0", kind: "send", text: "Look")
        command.attachment_ids = [id]
        let local = try await RemoteAttachmentInbox.receive(command) { id, ordinal, destination in
            #expect(ordinal == 0)
            let target = destination.appendingPathComponent(id.uuidString.lowercased())
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data([1]).write(to: target.appendingPathComponent("a.png"))
            return ("image/png", "hash")
        }
        let receipt = try #require(RemoteAttachmentInbox.receiptFolders(local.text, inbox: inbox).first)
        #expect(local.attachment_ids == nil && RemoteAttachmentInbox.imageFiles(in: receipt).map(\.lastPathComponent) == ["a.png"])
    }

    @Test func aWatchingTabGetsLiveTextAndMessagesKeepTheirDates() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = try workspace(chats: 2, in: folder), rig = ContentRig(model, folder)
        #expect(await rig.content.messages(chat: "missing") == nil)
        let first = try #require(await rig.content.messages(chat: "chat-0"))
        #expect(first.count == 50 && first.allSatisfy { $0.updated != nil })
        try await Task.sleep(for: .milliseconds(5))
        model.items.append(TranscriptItem(id: "new", kind: "user", text: "New"))
        let second = try #require(await rig.content.messages(chat: "chat-0"))
        #expect(Array(second.prefix(50)) == first && second.last?.id == "new" && (second.last?.updated ?? "") > (first.last?.updated ?? ""))
        #expect(rig.packets("changed").contains(["entity": "web", "device": rig.device, "chat": "chat-0"]))

        await rig.content.connected(rig.peer)
        await rig.receive("live", ["kind": "watch", "chat": "chat-1", "phone": UUID().uuidString])
        let session = AgentSessionReference(connection: .originalCodex, nativeID: "n")
        rig.content.observe(AgentEvent(session: session, payload: .delta(turn: "t", item: "reply", text: "Hel")), thread: "chat-1")
        rig.content.observe(AgentEvent(session: session, payload: .delta(turn: "t", item: "reply", text: "lo")), thread: "chat-1")
        await rig.eventually { rig.packets("live", "text").compactMap { $0["text"] }.joined() == "Hello" }
        #expect(rig.sent.value.filter { $0.0.type == "live" }.allSatisfy { $0.1 == [rig.peer.connection] })

        let phone = UUID().uuidString
        await rig.receive("live", ["kind": "project_chats", "project": project.id.uuidString, "phone": phone, "req": "r1"])
        await rig.receive("live", ["kind": "project_chats", "project": UUID().uuidString, "phone": phone, "req": "r2"])
        await rig.eventually { !rig.packets("live", "project_chats").isEmpty }
        #expect(rig.packets("live", "project_chats").map { $0["req"] } == ["r1"])
        rig.content.restart = .pending
        #expect(rig.packets("restart") == [["device": rig.device, "status": "pending"]])
        rig.content.stop()
    }

    @Test func aTabOpensACodingWorkerAndHearsWhyTheMacLeaves() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _) = try workspace(chats: 1, in: folder), rig = ContentRig(model, folder)
        model.state.chats[0].beginCodingWorker(CodingWorkerState(id: "w", goal: "Fix", model: "m", effort: "high", maxTurns: 9, timeoutSeconds: 60))
        model.items.append(TranscriptItem(id: "no", kind: "refusal", text: "Declined"))
        #expect(await rig.content.messages(chat: "chat-0")?.last?.role == "refusal")
        await rig.content.connected(rig.peer)
        let phone = UUID().uuidString
        for (req, id) in [("r1", "w"), ("r2", "missing")] {
            await rig.receive("live", ["kind": "work_detail", "chat": "chat-0", "target": "coding_worker", "id": id, "phone": phone, "req": req])
        }
        await rig.eventually { rig.packets("live", "work_detail").count == 2 }
        func detail(_ req: String) throws -> RemoteWorkDetail {
            let data = try #require(rig.packets("live", "work_detail").first { $0["req"] == req }?["data"])
            return try JSONDecoder().decode(RemoteWorkDetail.self, from: Data(data.utf8))
        }
        #expect(try detail("r1").prompt == "Fix" && detail("r2").notFound == true)
        rig.content.announceStop(.sleep)
        let notice = try #require(rig.sent.value.last)
        #expect(notice.0.type == "live" && notice.0.payload["kind"] == "host_status" && notice.0.payload["reason"] == "sleep" && notice.0.payload["at"] != nil)
        #expect(notice.1 == nil, "Every open page hears it")
        rig.content.stop()
    }

    @Test func dictationBelongsToTheTabThatStartedIt() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, _) = try workspace(chats: 1, in: folder), rig = ContentRig(model, folder), id = UUID().uuidString.lowercased()
        await rig.content.connected(rig.peer)
        func voice(_ kind: String, _ more: [String: String] = [:]) async { await rig.receive("voice", ["kind": kind, "chat": "chat-0", "id": id].merging(more) { own, _ in own }) }
        await voice("start")
        await rig.eventually { rig.packets("voice", "ready").count == 1 }
        let stranger = DirectEventsPeer(session: UUID(), connection: UUID())
        await rig.content.connected(stranger)
        await rig.content.receive(DirectEventsPacket(type: "voice", payload: ["kind": "cancel", "chat": "chat-0", "id": id, "device": rig.device]), from: stranger)
        await voice("audio", ["seq": "0", "audio": Data([1, 2]).base64EncodedString()])
        await voice("finish", ["seq": "1"])
        await rig.eventually { rig.packets("voice", "ended").count == 1 }
        #expect(rig.dictation.audio.value == Data([1, 2]) && rig.packets("voice", "final").first?["words"] == "done")
        rig.content.stop()
    }

    @Test func alertTextsAreLocalized() throws {
        for code in DirectRemoteAlertCode.allCases {
            let subject = PushSubject.directRemoteAlert(code: code)
            #expect(subject.kind == .hostHealth)
            let event = PushEvent(id: code.rawValue, subject: subject, chat: nil, project: "Switchboard", created: Date())
            for language in AppLanguage.allCases {
                let subscription = RemoteWebPushSubscription(id: UUID().uuidString, endpoint: "https://push.example.com/x", p256dh: "", auth: "", locale: language.rawValue)
                let request = WebPushRequest.alert(event: event, subscription: subscription, mac: UUID().uuidString, badge: nil, detail: false)
                let payload = try #require(JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
                #expect(payload["title"] as? String == subject.title(language: language))
                #expect(payload["body"] as? String == code.localizedBody(language: language))
                #expect(request.urgency == "high")
            }
            #expect(subject.title(language: .russian) != subject.title(language: .english))
            #expect(code.localizedBody(language: .russian) != code.localizedBody(language: .english))
        }
    }

    @Test func settingsSearchFindsDirectTailscale() {
        let target = AppSettingsTarget(tab: .advanced, advancedPanel: .mobile, anchor: "advanced.directRemote")
        for query in ["tailscale", "macbook", "прямой", "мост", "bridge", "direct"] {
            #expect(SettingsSearch.match(AppSettingsCatalog.entries(), query: query).local.contains { $0.target == target }, "\(query)")
        }
    }

    /// The expected value comes from `source_hash()` in `scripts/build-app.sh` for the same files.
    @Test func webSourceHashMatchesTheBuildScript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("web-hash-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, text) in ["index.html": "x", "tsconfig.app.json": "{}", "vite.config.ts": "v", "src/a/main.ts": "m", "public/icon.svg": "i", "README.md": "n", "src/.DS_Store": "d"] {
            let file = root.appendingPathComponent("Web/" + path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        #expect(DirectWebSources.hash(repository: root) == "df198ba7d0fbb887a4bcedfc0004045f440a970a1390a7405528e90387a57146")
        #expect(DirectWebSources.hash(repository: root.appendingPathComponent("none")) == nil)
    }

    @Test func settingsCardLaysOutInEveryProblemState() async {
        let rig = Rig()
        rig.serve.answers.value = [443: .conflict(port: 443, alternatives: [8443, 8444]), 8443: .unavailable(.httpsDisabled, activationURL: URL(string: "https://login.tailscale.com/f/serve"))]
        let view = NSHostingView(rootView: DirectRemoteSettingsView(host: rig.host).frame(width: 520))
        func height() -> CGFloat { view.layoutSubtreeIfNeeded(); return view.fittingSize.height }
        #expect(height() > 0 && height() < 700)
        await rig.host.enable()
        await rig.reach(.tailscaleConflict(port: 443, alternatives: [8443, 8444]))
        #expect(height() < 1000)
        await rig.host.selectPort(8443)
        await rig.host.mintPairingCode()
        #expect(height() < 1000)
        await rig.host.disable()
        #expect(DirectRemoteSettingsView.formatted("ABCD1234") == "ABCD-1234")
    }
}
