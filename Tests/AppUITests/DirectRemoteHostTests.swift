import AppCore
import AppKit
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
        let isSocketOpen = Box(false)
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
                    auth: auth, server: server, serveManager: serve,
                    adminSocket: { [unowned self] mint in
                        let new = FakeSocket(mint: mint, isOpen: isSocketOpen)
                        socket = new
                        return new
                    },
                    sleep: { [delays] delay in delays.update { $0.append(delay) }; try Task.checkCancellation() },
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
        let enabling = Task { await rig.host.enable() }
        await rig.eventually { rig.server.starts.value > 0 }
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
        #expect(rig.server.origins.value.last == "https://studio.test.ts.net")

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

    @Test func turningOffHoldsAfterARestartOfTheApp() async {
        let rig = Rig(), model = WorkspaceModel()
        #expect(!rig.host.autoEnable)
        rig.host.restoreOnLaunch(model: model)
        #expect(!rig.host.isEnabled, "Off until the user turns it on")
        await rig.host.enable()
        await rig.host.disable()
        let next = rig.makeHost()
        next.restoreOnLaunch(model: model)
        #expect(next.isEnabled)
        await next.turnOff()
        let last = rig.makeHost()
        last.restoreOnLaunch(model: model)
        #expect(last.autoEnable && !last.isEnabled)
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
