import AppCore
import AppKit
import DirectRemote
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import Network
import SwitchboardShared
import UserNotifications

enum DirectRemoteHostState: Equatable, Sendable {
    case stopped
    case starting
    case bindRetry(attempt: Int, maxAttempts: Int)
    case bindFailed
    case tailscaleConflict(port: Int, alternatives: [Int])
    case funnelBlocked(port: Int)
    case tailscaleUnavailable(TailscaleUnavailableReason, activationURL: URL?)
    case verifying(DirectServeEndpoint)
    case running(DirectServeEndpoint)
    case degraded(DirectServeEndpoint)
    case sleeping
    case stopping

    var endpoint: DirectServeEndpoint? {
        switch self {
        case .verifying(let endpoint), .running(let endpoint), .degraded(let endpoint): endpoint
        default: nil
        }
    }
    var alert: DirectRemoteAlertCode? {
        switch self {
        case .tailscaleConflict: .tailscaleConflict
        case .bindFailed: .bindFailed
        case .funnelBlocked: .funnelEnabled
        default: nil
        }
    }
    /// On the way to another state: the problem that was reported before may still be there.
    var isTransitional: Bool {
        switch self {
        case .starting, .bindRetry, .sleeping, .stopping: true
        default: false
        }
    }
}

// MARK: services

protocol DirectRemoteServing: Sendable {
    func start() async throws -> UInt16
    func stop(restarting: Bool) async
    func setPublicOrigin(_ origin: String?) async
}
extension DirectRemoteServer: DirectRemoteServing {}

protocol DirectServeManaging: Sendable {
    func setChangeHandler(_ handler: @escaping @Sendable (TailscaleServeState) -> Void) async
    @discardableResult func start(backendPort: UInt16, environmentId: String, httpsPort: Int?) async -> TailscaleServeState
    func stop() async
    func recheck() async
}
extension TailscaleServeManager: DirectServeManaging {}

protocol DirectAdminSocketing: Sendable {
    func start() throws
    func stop()
}
extension DirectAdminSocketServer: DirectAdminSocketing {}

enum DirectRemoteSystemEvent: Equatable, Sendable {
    case willSleep, didWake, displayDidWake, powerSourceChanged
    case network(isSatisfied: Bool)
}

/// The Direct Tailscale server of this Mac: starts and publishes it, keeps the Mac reachable and reports problems.
@MainActor final class DirectRemoteHost: ObservableObject {
    /// Runs in `applicationWillTerminate`, so every registered handler must return quickly.
    public static func shutdownOnTerminate() {
        DirectRemoteLifecycle.shared.shutdown()
    }

    /// What the host needs from outside; tests replace it and stay away from the Keychain, Tailscale and the system.
    struct Dependencies {
        var auth: DirectRemoteAuth
        var server: any DirectRemoteServing
        var serveManager: any DirectServeManaging
        var adminSocket: (_ mint: @escaping @Sendable () async -> String?) -> any DirectAdminSocketing
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        /// One pause before each repeated attempt, 60 seconds together.
        var bindRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(40)]
        var isPushReady: @MainActor (WorkspaceModel?) -> Bool
        var postPush: @MainActor (WorkspaceModel?, PushEvent) -> Void
        var postLocalNotification: @MainActor (DirectRemoteAlertCode) -> Void
        var isOnACPower: @MainActor () -> Bool
        var acquirePowerAssertion: @MainActor () -> IOPMAssertionID?
        var releasePowerAssertion: @MainActor (IOPMAssertionID) -> Void
        var beginActivity: @MainActor () -> any NSObjectProtocol
        var endActivity: @MainActor (any NSObjectProtocol) -> Void
        /// Reports system events until the returned closure runs.
        var observeSystemEvents: @MainActor (_ handler: @escaping @MainActor (DirectRemoteSystemEvent) -> Void) -> @MainActor () -> Void
        /// The bundled web app, compared with the web sources of `repository` when that is known.
        var webDist: @Sendable (_ repository: URL?) -> (status: DirectWebDistStatus, info: DirectWebBuildInfo?)
        var sshHostPublicKey: @Sendable () -> String?
    }

    /// Optional fields, so a file of another version still loads.
    private struct Config: Codable {
        /// nil until the user enables Direct Tailscale for the first time.
        var autoEnable: Bool?
        /// False after the user turned it off: a restart of the app must not open access again.
        var active: Bool?
        var httpsPort: Int?
        var sshHostOverride: String?
        var sshUserOverride: String?
    }

    @Published private(set) var state: DirectRemoteHostState = .stopped { didSet { if state != oldValue { stateChanged() } } }
    @Published private(set) var isEnabled = false
    @Published private(set) var activePairCode: DirectPairingCode?
    @Published private(set) var sessions: [DirectSessionSummary] = []
    @Published private(set) var actionError: String?
    /// The stored pairings are damaged or still hold a revoked client; only "Revoke all" repairs that.
    @Published private(set) var needsRevokeAll = false
    @Published private(set) var webDistStatus: DirectWebDistStatus = .ok
    @Published private(set) var webBuildInfo: DirectWebBuildInfo?
    @Published private(set) var sshHostPublicKey: String?
    @Published private var discoveredSSHHost = ""
    @Published private var config: Config

    var autoEnable: Bool {
        get { config.autoEnable ?? false }
        set { config.autoEnable = newValue; saveConfig() }
    }
    /// nil: 443, and an occupied 443 is a conflict for the user to resolve.
    var httpsPort: Int? { config.httpsPort }
    var sshHostOverride: String {
        get { config.sshHostOverride ?? "" }
        set { config.sshHostOverride = newValue; saveConfig() }
    }
    var sshUserOverride: String {
        get { config.sshUserOverride ?? "" }
        set { config.sshUserOverride = newValue; saveConfig() }
    }
    /// Empty until Tailscale reports the name of this Mac.
    var effectiveSSHHost: String { Self.override(config.sshHostOverride) ?? discoveredSSHHost }
    var effectiveSSHUser: String { Self.override(config.sshUserOverride) ?? NSUserName() }

    private let configFile: URL
    private let makeDependencies: @MainActor () -> Dependencies
    /// Created at first use: most models in tests and background contexts never touch Direct Tailscale.
    private lazy var dependencies = makeDependencies()
    private weak var model: WorkspaceModel?

    /// Changes at every start, stop and sleep, so work that waited across one of them ends.
    private var run = 0
    private var isSleeping = false
    private var backend: (port: UInt16, environmentId: String)?
    private var bindTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var serveStop: Task<Void, Never>?
    private var serveStates: Task<Void, Never>?
    private var adminSocket: (any DirectAdminSocketing)?
    private var stopObserving: (@MainActor () -> Void)?
    private var assertion: IOPMAssertionID?
    private var activity: (any NSObjectProtocol)?
    private var isNetworkSatisfied: Bool?
    private var reportedAlert: DirectRemoteAlertCode?

    init(configFile: URL = Locations.root.appendingPathComponent("direct-remote-config.json"),
         dependencies: @escaping @MainActor () -> Dependencies = { .live }) {
        self.configFile = configFile; makeDependencies = dependencies
        config = (try? Data(contentsOf: configFile)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) } ?? Config()
    }

    private static func override(_ text: String?) -> String? {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
    private func saveConfig() {
        do {
            try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(config).write(to: configFile, options: .atomic)
        } catch {
            actionError = L10n.text("Настройки прямого Tailscale не сохранены: \(error.localizedDescription)",
                                    "Direct Tailscale settings were not saved: \(error.localizedDescription)")
        }
    }

    // MARK: on and off

    /// Called once from app boot, so tests and background model instances never listen. Does not wait for Tailscale.
    func restoreOnLaunch(model: WorkspaceModel) {
        self.model = model
        guard autoEnable, config.active == true, !isEnabled else { return }
        begin()
    }

    /// Returns when the first start settled.
    func enable() async {
        guard !isEnabled else { return }
        config.autoEnable = config.autoEnable ?? true
        config.active = true
        saveConfig()
        await begin().value
    }

    /// The user's choice, which also holds after a restart; `disable` alone ends only this run.
    func turnOff() async {
        config.active = false
        saveConfig()
        await disable()
    }

    func disable(restarting: Bool = false) async {
        if isEnabled {
            isEnabled = false; isSleeping = false; run += 1
            let run = run, services = dependencies
            state = .stopping
            reportedAlert = nil
            stopObserving?(); stopObserving = nil
            adminSocket?.stop(); adminSocket = nil
            updatePower()
            bindTask?.cancel()
            let binding = bindTask
            stopTask = Task {
                await clearPairingCode()
                await binding?.value
                // Clients get the close code while the address still works.
                await services.server.stop(restarting: restarting)
                backend = nil
                await stopServe().value
                if run == self.run { state = .stopped }
            }
        }
        await stopTask?.value
    }

    /// Starts again after a problem; the user saw the report, so the same problem is reported again.
    func retry() async {
        guard isEnabled else { await enable(); return }
        guard !isSleeping else { return }
        if state.endpoint != nil { await dependencies.serveManager.recheck(); return }
        reportedAlert = nil
        await start(rebinding: true).value
    }

    func selectPort(_ port: Int?) async {
        config.httpsPort = port == 443 ? nil : port
        saveConfig()
        guard isEnabled, !isSleeping else { return }
        reportedAlert = nil
        await start().value
    }

    @discardableResult private func begin() -> Task<Void, Never> {
        isEnabled = true
        observeServe()
        stopObserving = dependencies.observeSystemEvents { [weak self] in self?.handle($0) }
        updatePower()
        let socket = dependencies.adminSocket { [weak self] in await self?.mintForRecovery() }
        do { try socket.start(); adminSocket = socket } catch {
            AppLog.remote.error("Direct Tailscale: the admin socket did not start: \(error.localizedDescription, privacy: .public)")
            actionError = L10n.text("Код подключения по SSH недоступен: \(error.localizedDescription)",
                                    "Pairing codes over SSH are not available: \(error.localizedDescription)")
        }
        return start()
    }

    private func start(rebinding: Bool = false) -> Task<Void, Never> {
        run += 1
        let run = run, services = dependencies, previous = bindTask, stopping = stopTask
        previous?.cancel()
        state = .starting
        let binding = Task {
            await stopping?.value
            await previous?.value
            guard run == self.run else { return }
            if rebinding { await services.server.stop(restarting: false); backend = nil }
            if backend == nil { await bind(run) }
        }
        bindTask = binding
        return Task {
            await binding.value
            guard run == self.run, backend != nil else { return }
            await stopServe().value
            guard run == self.run, let backend else { return }
            await services.serveManager.start(backendPort: backend.port, environmentId: backend.environmentId, httpsPort: httpsPort)
        }
    }

    /// The first attempt and one more after each delay.
    private func bind(_ run: Int) async {
        let delays = dependencies.bindRetryDelays
        for attempt in 0...delays.count {
            if attempt > 0 {
                state = .bindRetry(attempt: attempt, maxAttempts: delays.count)
                try? await dependencies.sleep(delays[attempt - 1])
                guard run == self.run else { return }
                state = .starting
            }
            do {
                let environmentId = try await dependencies.auth.environmentId()
                let port = try await dependencies.server.start()
                // Also when this run is over: the next one uses the server, or `disable` stops it.
                backend = (port, environmentId)
                if attempt > 0, !needsRevokeAll { actionError = nil }
                return
            } catch {
                AppLog.remote.error("Direct Tailscale: start \(attempt + 1, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                noteStorageProblem(error)
            }
            guard run == self.run else { return }
        }
        state = .bindFailed
    }

    /// Calls run one after another: a `stop` that waits for its child would otherwise report `.stopped` over a newer start.
    @discardableResult private func stopServe() -> Task<Void, Never> {
        let previous = serveStop, services = dependencies
        let task = Task {
            await previous?.value
            await services.server.setPublicOrigin(nil)
            await services.serveManager.stop()
        }
        serveStop = task
        return task
    }

    // MARK: serve states

    private func observeServe() {
        guard serveStates == nil else { return }
        let (states, continuation) = AsyncStream<TailscaleServeState>.makeStream()
        let manager = dependencies.serveManager
        serveStates = Task { [weak self] in
            await manager.setChangeHandler { continuation.yield($0) }
            for await state in states { await self?.apply(state) }
        }
    }

    private func apply(_ new: TailscaleServeState) async {
        let next: DirectRemoteHostState? = switch new {
        case .stopped: nil // Only between two starts; the host sets its own state.
        case .starting: .starting
        case .conflict(let port, let alternatives): .tailscaleConflict(port: port, alternatives: alternatives)
        case .funnelBlocked(let port): .funnelBlocked(port: port)
        case .unavailable(let reason, let url): .tailscaleUnavailable(reason, activationURL: url)
        case .verifying(let endpoint): .verifying(endpoint)
        case .running(let endpoint): .running(endpoint)
        case .degraded(let endpoint): .degraded(endpoint)
        }
        // A state from before a sleep, a stop or a new bind arrives late and no longer counts.
        func isCurrent() -> Bool { isEnabled && !isSleeping && backend != nil }
        await dependencies.server.setPublicOrigin(isCurrent() ? next?.endpoint?.origin : nil)
        guard isCurrent(), let next else { return }
        if let endpoint = next.endpoint { discoveredSSHHost = endpoint.sshHost }
        state = next
    }

    // MARK: alerts

    private func stateChanged() {
        AppLog.remote.notice("Direct Tailscale: \(String(describing: self.state), privacy: .public)")
        guard let code = state.alert else {
            if !state.isTransitional { reportedAlert = nil }
            return
        }
        guard code != reportedAlert else { return }
        reportedAlert = code
        if dependencies.isPushReady(model) {
            // A new ID each time: the outbox drops an ID it has already sent.
            dependencies.postPush(model, PushEvent(id: "\(code.rawValue):\(UUID().uuidString.lowercased())", subject: .directRemoteAlert(code: code),
                                                   chat: nil, project: AppIdentity.displayName, created: Date()))
        } else {
            dependencies.postLocalNotification(code)
        }
    }

    // MARK: sleep, power and network

    private func handle(_ event: DirectRemoteSystemEvent) {
        switch event {
        case .willSleep: systemWillSleep()
        case .didWake: systemDidWake()
        case .displayDidWake: displayDidWake()
        case .powerSourceChanged: updatePower()
        case .network(let isSatisfied):
            let isBack = isSatisfied && isNetworkSatisfied == false
            isNetworkSatisfied = isSatisfied
            if isBack { recheck() }
        }
    }
    func systemWillSleep() {
        guard isEnabled, !isSleeping else { return }
        isSleeping = true; run += 1
        bindTask?.cancel()
        state = .sleeping
        updatePower()
        stopServe()
    }
    func systemDidWake() {
        guard isEnabled, isSleeping else { return }
        isSleeping = false
        updatePower()
        _ = start()
    }
    func displayDidWake() { recheck() }
    private func recheck() {
        guard isEnabled, !isSleeping else { return }
        let manager = dependencies.serveManager
        Task { await manager.recheck() }
    }

    /// Holds the idle-sleep assertion on external power only, and keeps App Nap away while the server runs.
    private func updatePower() {
        let isServing = isEnabled && !isSleeping
        if isServing, dependencies.isOnACPower() {
            assertion = assertion ?? dependencies.acquirePowerAssertion()
        } else if let held = assertion {
            dependencies.releasePowerAssertion(held); assertion = nil
        }
        if isServing {
            activity = activity ?? dependencies.beginActivity()
        } else if let current = activity {
            dependencies.endActivity(current); activity = nil
        }
    }

    // MARK: pairing

    func mintPairingCode() async {
        guard isEnabled else { return }
        let code = await dependencies.auth.mintPairingCode()
        // Turned off in the meantime: the code must not work after the next start.
        if isEnabled { activePairCode = code } else { await clearPairingCode() }
    }
    /// For `scripts/direct-pair-code.sh`; the new code replaces the one in Settings.
    private func mintForRecovery() async -> String? {
        await mintPairingCode()
        return activePairCode?.code
    }
    func clearPairingCode() async {
        activePairCode = nil
        // A code that has already expired replaces the active one.
        _ = await dependencies.auth.mintPairingCode(lifetime: 0)
    }

    /// Does nothing before the first start, so opening Settings does not touch the Keychain.
    func refreshSessions() async {
        guard isEnabled || config.active != nil else { return }
        do {
            let current = try await dependencies.auth.summaries().sorted { $0.createdAt > $1.createdAt }
            if current != sessions { sessions = current }
        } catch {
            noteStorageProblem(error)
            return
        }
        guard let code = activePairCode else { return }
        let mintedAt = code.expiresAt.addingTimeInterval(-DirectRemoteAuth.codeLifetime)
        if code.expiresAt <= Date() || sessions.contains(where: { $0.createdAt >= mintedAt }) { activePairCode = nil }
    }

    func revokeSession(id: UUID) async {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let auth = dependencies.auth
        await revoke {
            switch session.kind {
            case .web: _ = try await auth.revokeSession(id)
            case .bridge: _ = try await auth.revokeBridge(id)
            }
        }
    }
    func revokeAll() async {
        let auth = dependencies.auth
        activePairCode = nil
        await revoke { try await auth.revokeAll() }
    }
    private func revoke(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            // Each save writes the whole state, so it also completes an earlier failed one.
            actionError = nil; needsRevokeAll = false
        } catch {
            needsRevokeAll = true
            actionError = L10n.text("Доступ закрыт сейчас, но Связка ключей не сохранила отзыв. После перезапуска доступ может вернуться. Нажми «Отозвать все». Ошибка: \(error.localizedDescription)",
                                    "Access ended now, but the Keychain did not save the change. Access may return after a restart. Click Revoke all. Error: \(error.localizedDescription)")
        }
        await refreshSessions()
    }
    private func noteStorageProblem(_ error: any Error) {
        // The port has its own state; the text here is about stored pairings.
        guard !(error is DirectRemoteServerError), !needsRevokeAll else { return }
        if error as? DirectRemoteAuthError == .corruptState {
            needsRevokeAll = true
            actionError = L10n.text("Сохранённые подключения повреждены. Нажми «Отозвать все», чтобы начать заново.",
                                    "The stored pairings are damaged. Click Revoke all to start again.")
        } else {
            actionError = L10n.text("Не удалось запустить сервер или прочитать подключения: \(error.localizedDescription)",
                                    "Could not start the server or read the pairings: \(error.localizedDescription)")
        }
    }

    /// Facts for Settings that come from files.
    func refreshDetails() async {
        let readWebDist = dependencies.webDist, readHostKey = dependencies.sshHostPublicKey
        let repository = model.flatMap { $0.verificationObserver.runningBuild.hostProject(in: $0) }.map { URL(fileURLWithPath: $0.path) }
        let (web, key) = await Task.detached { (readWebDist(repository), readHostKey()) }.value
        webDistStatus = web.status; webBuildInfo = web.info; sshHostPublicKey = key
    }
}

// MARK: live services

extension DirectRemoteHost.Dependencies {
    @MainActor static var live: Self {
        let auth = DirectRemoteAuth()
        return Self(
            auth: auth, server: DirectRemoteServer(auth: auth), serveManager: TailscaleServeManager(),
            adminSocket: { DirectAdminSocketServer(mint: $0) },
            isPushReady: { model in
                guard let remote = model?.mobileRemote else { return false }
                return remote.enabled && remote.pushEnabled && remote.push.webPushReady
            },
            postPush: { model, event in model?.mobileRemote.push.post(event) },
            postLocalNotification: { code in
                // System notifications need an app bundle.
                guard Bundle.main.bundleURL.pathExtension == "app" else { return }
                let content = UNMutableNotificationContent()
                content.title = code.localizedTitle()
                content.body = code.localizedBody()
                content.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: code.rawValue, content: content, trigger: nil), withCompletionHandler: nil)
            },
            isOnACPower: {
                let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
                return IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String == kIOPSACPowerValue
            },
            acquirePowerAssertion: {
                var id: IOPMAssertionID = 0
                let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                         "Switchboard Direct Tailscale Remote" as CFString, &id)
                return result == kIOReturnSuccess ? id : nil
            },
            releasePowerAssertion: { IOPMAssertionRelease($0) },
            beginActivity: {
                ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Switchboard Direct Tailscale Remote")
            },
            endActivity: { ProcessInfo.processInfo.endActivity($0) },
            observeSystemEvents: { handler in
                let observer = DirectRemoteSystemObserver(handler)
                return { observer.stop() }
            },
            webDist: { repository in
                let dist = DirectWebDist(expectedSourceHash: repository.flatMap(DirectWebSources.hash))
                return (dist.status(), dist.buildInfo())
            },
            sshHostPublicKey: { TailscaleServeManager.sshHostPublicKey() })
    }
}

@MainActor private final class DirectRemoteSystemObserver {
    private let handler: @MainActor (DirectRemoteSystemEvent) -> Void
    private var observers: [any NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private let network = NWPathMonitor()

    init(_ handler: @escaping @MainActor (DirectRemoteSystemEvent) -> Void) {
        self.handler = handler
        let events: [(Notification.Name, DirectRemoteSystemEvent)] = [
            (NSWorkspace.willSleepNotification, .willSleep), (NSWorkspace.didWakeNotification, .didWake),
            (NSWorkspace.screensDidWakeNotification, .displayDidWake)
        ]
        observers = events.map { name, event in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // Synchronous: the Mac may sleep before a queued task runs.
                MainActor.assumeIsolated { self?.handler(event) }
            }
        }
        powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let observer = Unmanaged<DirectRemoteSystemObserver>.fromOpaque(context).takeUnretainedValue()
            // The source runs on the main run loop.
            MainActor.assumeIsolated { observer.handler(.powerSourceChanged) }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        network.pathUpdateHandler = { [weak self] path in
            let isSatisfied = path.status == .satisfied
            Task { @MainActor in self?.handler(.network(isSatisfied: isSatisfied)) }
        }
        network.start(queue: .main)
    }

    func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        powerSource = nil
        network.cancel()
    }
}

/// `webSourceHash` of a checkout: the same value as `source_hash()` in `scripts/build-app.sh`.
enum DirectWebSources {
    static func hash(repository: URL) -> String? {
        let files = FileManager.default, web = repository.appendingPathComponent("Web", isDirectory: true)
        guard let top = try? files.contentsOfDirectory(atPath: web.path) else { return nil }
        var names = top.filter {
            ["index.html", "package.json", "package-lock.json"].contains($0) || ($0.hasPrefix("tsconfig") && $0.hasSuffix(".json")) || $0.hasPrefix("vite.config.")
        }
        for folder in ["public", "src"] {
            names += (files.enumerator(atPath: web.appendingPathComponent(folder).path)?.allObjects as? [String] ?? []).map { folder + "/" + $0 }
        }
        var lines = Data()
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) where !name.hasSuffix(".DS_Store") {
            let file = web.appendingPathComponent(name)
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            guard let content = try? Data(contentsOf: file) else { return nil }
            lines += Data("Web/\(name)\0\(DirectHMAC.sha256Hex(content))\n".utf8)
        }
        return DirectHMAC.sha256Hex(lines)
    }
}
