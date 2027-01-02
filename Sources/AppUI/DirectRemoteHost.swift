import AgentContract
import AppCore
import AppKit
import AppTranscript
import Combine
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
    func setBackend(_ backend: (any DirectRemoteBackend)?) async
    /// To these tabs, or with nil to every signed-in browser.
    func send(_ packet: DirectEventsPacket, to connections: Set<UUID>?)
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
        var attachments: DirectAttachmentsHandler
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
        /// nil until the user enables Direct Tailscale for the first time, false after they turned it off:
        /// a restart of the app must not open access then.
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
    private(set) var content: DirectRemoteContent?
    /// The app restart shown to browsers; `WorkspaceModel.restartRequested` sets it.
    var restart: RemoteRestart? { didSet { content?.restart = restart } }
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
        guard config.active == true, !isEnabled else { return }
        begin()
    }

    /// Returns when the first start settled.
    func enable() async {
        guard !isEnabled else { return }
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
                if restarting { content?.restart = .restarting }
                content?.announceStop(restarting ? .restarting : model?.shuttingDown == true ? .shutdown : .disabled)
                await detachContent()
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
            await attachContent()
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

    /// The server answers content requests from now on; the model is known after `restoreOnLaunch`.
    private func attachContent() async {
        guard isEnabled, content == nil, let model, let backend else { return }
        let server = dependencies.server
        let content = DirectRemoteContent(
            model: model, device: backend.environmentId.lowercased(), folder: configFile.deletingLastPathComponent(), attachments: dependencies.attachments,
            sshTarget: { [weak self] in await self?.sshTarget() ?? .init() },
            send: { server.send($0, to: $1) })
        content.restart = restart
        self.content = content
        await server.setBackend(content)
    }
    private func detachContent() async {
        content?.stop(); content = nil
        await dependencies.server.setBackend(nil)
    }
    private func sshTarget() async -> DirectRemoteContent.SSHTarget {
        if sshHostPublicKey == nil {
            let read = dependencies.sshHostPublicKey
            sshHostPublicKey = await Task.detached { read() }.value
        }
        return .init(host: effectiveSSHHost.isEmpty ? nil : effectiveSSHHost, user: effectiveSSHUser, hostPublicKey: sshHostPublicKey)
    }
    func observe(_ event: AgentEvent, thread: String?) { content?.observe(event, thread: thread) }
    func publishNow() { content?.publishNow() }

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
        content?.announceStop(.sleep)
        stopServe()
    }
    func systemDidWake() {
        guard isEnabled, isSleeping else { return }
        isSleeping = false
        updatePower()
        content?.didWake()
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

// MARK: content

/// What paired browsers see and do: the snapshot, messages, commands, live text and dictation. The Supabase counterpart is
/// `MobileRemoteHost`; its answers to detail requests are shared.
@MainActor final class DirectRemoteContent: DirectRemoteBackend {
    struct SSHTarget: Sendable { var host: String?; var user: String?; var hostPublicKey: String? }
    private struct LiveMessage {
        var id: String, role: String, text: String, origin: MessageOrigin?, at: String?, duration: Int?
    }
    /// A message as it was last served; `updated` changes only with the rest.
    private struct ServedMessage {
        var input: MobileRemoteHost.WebMessageInput
        var turn: String?
        var slideRevision: UInt64
        var message: RemoteWebMessage
    }
    private struct Voice {
        let id: String, connection: UUID
        var session: (any DictationSession)?
        var sequence = 0
        var work: Task<Void, Never>?, timeout: Task<Void, Never>?
    }

    /// Model changes arrive at delta rate while a chat streams.
    static let publicationInterval: Duration = .seconds(1)
    private static let commandLimit = 30, storedTextLimit = 4000

    let device: String
    var owner: String { "direct:" + device }
    private weak var model: WorkspaceModel?
    private let attachments: DirectAttachmentsHandler
    private let readSSHTarget: @MainActor () async -> SSHTarget
    private let dictation: @Sendable () async -> Result<any DictationSession, DictationFailure>
    private let send: @Sendable (DirectEventsPacket, Set<UUID>?) -> Void
    private var projects: Set<String> { model?.state.remoteProjectIDs ?? [] }

    private var history = DirectSnapshotHistory()
    private var isDirty = true
    private var refreshing: Task<Void, Never>?
    private let publication = RemoteEventWork(), liveWork = RemoteEventWork()
    private var modelChanges: AnyCancellable?
    private var served: [String: [ServedMessage]] = [:]
    private let imagePreviews = RemoteGeneratedImagePreviews()

    /// Newest first.
    private var log: [RemoteCommand]
    private let logFile: URL
    private let journal: RemoteJournal
    private var lastCommand: Task<Void, Never>?

    /// Open tabs, and the chat each one shows.
    private var tabs: Set<UUID> = [], watched: [UUID: String] = [:]
    /// Chat ID -> messages streamed in this run of the app, in full.
    private var streamed: [String: [LiveMessage]] = [:]
    private var tools: [String: String] = [:]
    private var replies: [String: RemoteLiveReply] = [:]
    private var endedReplies: [String: [[String: String]]] = [:]
    private var sentActivity: [String: [String: String]] = [:], sentWork: [String: String] = [:]
    /// Grows across app launches too, so a tab never takes a new launch's text for an old run.
    private var liveRun = Int(Date().timeIntervalSince1970 * 1000)
    private var voice: Voice?

    /// Open connections of bridges.
    private var bridges: Set<UUID> = []
    private let serversMonitor: AgentServersMonitor
    /// Held while any client is connected.
    private var serversWatch: AgentServersDirectWatch?
    /// Nil until the first scan for the connected clients.
    private var sentServers: [DirectDevServer]?
    private var isStopped = false
    private(set) lazy var hostLoad = HostLoadBroadcaster(
        canSend: { [weak self] in self.map { !$0.tabs.isEmpty && !$0.isStopped } ?? false },
        queue: { [weak self] in self?.model?.verificationObserver.hostLoadQueue ?? .init() },
        send: { [weak self] in
            guard let self else { return }
            sendHostLoad($0, to: tabs)
        })
    var restart: RemoteRestart? { didSet { if restart != oldValue { sendRestart(to: nil) } } }

    init(model: WorkspaceModel, device: String, folder: URL, attachments: DirectAttachmentsHandler, sshTarget: @escaping @MainActor () async -> SSHTarget,
         dictation: @escaping @Sendable () async -> Result<any DictationSession, DictationFailure> = { await AgentIntegrationFactory.dictationSession(project: nil, branch: nil) },
         serversMonitor: AgentServersMonitor = .shared,
         send: @escaping @Sendable (DirectEventsPacket, Set<UUID>?) -> Void) {
        self.model = model; self.device = device; self.attachments = attachments; readSSHTarget = sshTarget; self.dictation = dictation; self.send = send
        self.serversMonitor = serversMonitor
        journal = RemoteJournal(file: folder.appendingPathComponent("direct-remote-journal.json"))
        logFile = folder.appendingPathComponent("direct-remote-commands.json")
        log = (try? Data(contentsOf: logFile)).flatMap { try? JSONDecoder().decode([RemoteCommand].self, from: $0) } ?? []
        // The app ended while they ran. They are never run again.
        for index in log.indices where log[index].status == "pending" { log[index].status = "uncertain" }
        let backlog = model.autonomyBacklogGrooming.objectWillChange.merge(with: model.autonomyBacklogExecutor.objectWillChange, model.backlogStore.objectWillChange)
        modelChanges = model.changes.merge(with: model.transcript.objectWillChange.map { _ in () }, model.overviewChanges, backlog.map { _ in () },
                                           model.verificationObserver.$snapshots.dropFirst().removeDuplicates().map { _ in () })
            .sink { [weak self] in self?.modelChanged() }
    }

    func stop() {
        modelChanges = nil
        publication.cancel(); liveWork.cancel()
        endVoice()
        tabs = []; watched = [:]; bridges = []
        isStopped = true
        hostLoad.stop()
        updateServersWatch()
    }

    // MARK: snapshot

    private func modelChanged() {
        isDirty = true
        for chat in Set(watched.values) { requestLive(chat) }
        requestPublication()
    }
    func publishNow() {
        isDirty = true
        requestPublication(delay: .zero)
    }
    private func requestPublication(delay: Duration = publicationInterval) {
        // Without an open page nobody waits for the event; the next request builds the snapshot.
        guard !tabs.isEmpty else { return }
        publication.enqueue(delay: delay, operation: { [weak self] in await self?.refresh() }, failure: { _ in })
    }

    /// One build at a time; a caller that waited gets a snapshot not older than its call.
    private func refresh() async {
        while let refreshing { await refreshing.value }
        guard isDirty else { return }
        isDirty = false
        let work = Task {
            await rebuild()
            refreshing = nil
        }
        refreshing = work
        await work.value
    }

    private func rebuild() async {
        guard let model else { return }
        var next = await model.remoteSnapshot(projects: projects, profile: .direct)
        for index in next.projects.indices {
            next.projects[index].canUseWeb = true
            next.projects[index].attachmentVersion = 2
        }
        let old = Dictionary((history.snapshot?.chats ?? []).map { ($0.id, $0.messages) }, uniquingKeysWith: { first, _ in first })
        for index in next.chats.indices {
            let id = next.chats[index].id
            if let chat = model.chat(id), let project = model.project(chat.projectID) {
                let jobs = await RemoteAttachmentInbox.loadStatuses(project: project.id, root: chat.workingDirectory(in: project), chat: id)
                next.chats[index].audioJobs = jobs.isEmpty ? nil : jobs
            }
            next.chats[index].webMessages = min(next.chats[index].totalMessages ?? next.chats[index].messages.count, WebChats.messageLimit)
            if next.chats[index].running, let tool = tools[id] { next.chats[index].activity = tool }
            overlay(&next.chats[index].messages, chat: id, old: old[id] ?? [])
        }
        let listed = Set(next.chats.map(\.id))
        streamed = streamed.filter { listed.contains($0.key) }
        tools = tools.filter { listed.contains($0.key) }
        served = served.filter { listed.contains($0.key) }
        if history.record(next, projects: projectMetas(model)) {
            send(DirectEventsPacket(type: DirectEventsPacket.changed, payload: ["entity": "device", "device": device, "revision": String(history.revision)]), nil)
        }
        // Reading them also reports what changed. Nothing served yet: the tab reads the messages itself.
        for chat in Set(watched.values) where served[chat] != nil { _ = await messages(chat: chat) }
    }

    /// The folders of the shared projects. They never go into `RemoteSnapshot`, which the cloud gets too.
    private func projectMetas(_ model: WorkspaceModel) -> [String: DirectProjectMeta] {
        let shared = projects
        return Dictionary(uniqueKeysWithValues: model.state.projects.filter { shared.contains($0.id.uuidString) }.map { project in
            (project.id.uuidString, DirectProjectMeta(projectRoot: project.path, extraRoots: (project.extraRoots ?? []).map { .init(path: $0.path, writable: $0.writable) }))
        })
    }

    /// Adds streamed messages the store does not have yet. The one the agent still writes stays as it was: tabs get its text live.
    private func overlay(_ messages: inout [RemoteMessage], chat: String, old: [RemoteMessage]) {
        if chat != model?.chatID, let live = streamed[chat] {
            let limit = max(messages.count, RemoteSnapshotProfile.direct.additionalMessages)
            for item in live {
                let message = RemoteMessage(id: item.id, role: item.role, fullText: item.text, origin: item.origin, at: item.at, duration: item.duration)
                if let index = messages.firstIndex(where: { $0.id == item.id }) { messages[index] = message } else { messages.append(message) }
            }
            messages = Array(messages.suffix(limit))
        }
        guard let writing = unfinishedMessage(chat), let index = messages.firstIndex(where: { $0.id == writing }) else { return }
        if let kept = old.first(where: { $0.id == writing }) { messages[index] = kept } else { messages.remove(at: index) }
    }
    private func unfinishedMessage(_ chat: String) -> String? {
        model?.isChatWorking(chat) == true ? replies[chat]?.message : nil
    }

    func snapshot() async -> DirectRemoteEnvelope? {
        isDirty = true
        await refresh()
        let ssh = await readSSHTarget()
        guard let model, let snapshot = history.snapshot else { return nil }
        var device = RemoteDevice(id: self.device, owner: owner, snapshot: snapshot)
        device.revision = history.revision
        var folders: [String: DirectChatMeta] = [:]
        for listed in snapshot.chats {
            guard let chat = model.chat(listed.id), let project = model.project(chat.projectID) else { continue }
            folders[chat.id] = DirectChatMeta(cwd: chat.workingDirectory(in: project))
        }
        return DirectRemoteEnvelope(device: device, sshHost: ssh.host, sshUser: ssh.user, sshHostPublicKey: ssh.hostPublicKey, projects: history.projects ?? [:], chats: folders)
    }

    func changes(since: Int64) async -> DirectSnapshotDelta? {
        await refresh()
        return history.delta(since: since, device: device, owner: owner)
    }

    // MARK: messages

    /// A chat of a shared project that is not in the archive; the archive has its own requests.
    private func sharedChat(_ id: String) -> Chat? {
        model?.chat(id).flatMap { $0.takesMessages && projects.contains($0.projectID.uuidString) ? $0 : nil }
    }

    func messages(chat id: String) async -> [RemoteWebMessage]? {
        guard let model, let chat = sharedChat(id), let stored = await model.webMessages(id, limit: WebChats.messageLimit) else { return nil }
        let slideRevision = await RemoteSlideArchive.shared.revision
        let times = RemoteMessage.resolveTimestamps(for: stored, running: model.isChatWorking(id), runningTurnID: model.runs[id]?.turnID,
                                                    runningSince: model.runActivity(threadID: id).1, formatDate: WorkspaceModel.remoteTimestampFormatter.string(from:))
        let inputs = zip(stored, times).map { item, time in
            MobileRemoteHost.WebMessageInput(id: item.id, role: item.kind, text: item.text, turnID: item.turnID, origin: item.origin, at: time.at, duration: time.duration)
        }
        let live = id == model.chatID ? [] : (streamed[id] ?? []).map {
            MobileRemoteHost.WebMessageInput(id: $0.id, role: $0.role, text: $0.text, turnID: nil, origin: $0.origin, at: $0.at, duration: $0.duration)
        }
        let prepared = await MobileRemoteHost.prepareWebMessages(stored: inputs, live: live, limit: WebChats.messageLimit, previousSeqs: [:])
        let known = Dictionary((served[id] ?? []).map { ($0.message.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [ServedMessage] = []
        for (input, fresh) in zip(prepared.list, prepared.messages) {
            if input.id == unfinishedMessage(id) {
                if let kept = known[input.id] { result.append(kept) }
                continue
            }
            var next = ServedMessage(input: input, turn: prepared.turnByMessage[input.id], slideRevision: slideRevision, message: fresh)
            if let same = known[input.id], same.input == input, same.turn == next.turn, same.slideRevision == slideRevision {
                next.message = same.message
            } else if let previews = await previews(input, turn: next.turn, chat: chat) {
                next.message.images = previews.images.isEmpty ? nil : previews.images
                next.message.imageError = previews.failed ? true : nil
            }
            result.append(next)
        }
        // From here without a pause, so two readers cannot give one message two places or dates.
        let latest = Dictionary((served[id] ?? []).map { ($0.message.id, $0.message) }, uniquingKeysWith: { first, _ in first })
        let order = WebChats.sequence(result.map(\.message.id), previous: latest.mapValues(\.seq)), now = DirectTimestamp.string(Date())
        for (index, seq) in zip(result.indices, order) {
            result[index].message.seq = seq
            let old = latest[result[index].message.id]
            result[index].message.updated = old?.updated
            if old == nil || old != result[index].message { result[index].message.updated = now }
        }
        // Whoever finds the change reports it: other tabs show the chat too.
        if let before = served[id], before.map(\.message) != result.map(\.message) {
            send(DirectEventsPacket(type: DirectEventsPacket.changed, payload: ["entity": "web", "device": device, "chat": id]), nil)
        }
        served[id] = result
        return result.map(\.message)
    }

    private func previews(_ message: MobileRemoteHost.WebMessageInput, turn: String?, chat: Chat) async -> RemoteGeneratedImagePreviews.Result? {
        guard let project = model?.project(chat.projectID) else { return nil }
        let folder = URL(fileURLWithPath: chat.workingDirectory(in: project), isDirectory: true)
        let roots = [folder, URL(fileURLWithPath: project.path, isDirectory: true)] + (project.extraRoots ?? []).map { URL(fileURLWithPath: $0.path, isDirectory: true) }
            + [DroppedFiles.directory]
        switch message.role {
        case "user":
            return await imagePreviews.received(text: message.text, project: project.id, chat: chat.id, originals: true, allowedRoots: roots, baseDirectory: folder,
                                                maxCount: 16, maxPerImageBytes: 160 * 1024, videos: true)
        case "assistant":
            return await imagePreviews.previews(text: message.text, session: chat.nativeSession, scope: Self.scope(chat), turn: turn, allowedRoots: roots,
                                                baseDirectory: folder, maxCount: 16, maxPerImageBytes: 160 * 1024, videos: true)
        default: return nil
        }
    }
    private static func scope(_ chat: Chat) -> String { chat.projectID.uuidString + "/" + chat.id }

    func original(chat id: String, image: String) async -> URL? {
        guard let chat = sharedChat(id) else { return nil }
        return await RemoteSlideArchive.shared.original(scope: Self.scope(chat), id: image)
    }

    func activity() async -> [String: String] {
        await refresh()
        var result: [String: String] = [:]
        for chat in (history.snapshot?.chats ?? []).compactMap({ model?.chat($0.id) }) {
            result[chat.id] = WorkspaceModel.remoteTimestampFormatter.string(from: WebChats.lastActive(updated: chat.updated, webSince: chat.webSince) ?? chat.updated)
        }
        return result
    }

    // MARK: commands

    func commands() async -> [RemoteCommand] { Array(log.prefix(Self.commandLimit)) }
    func command(_ id: String) async -> RemoteCommand? { log.first { $0.id == id.lowercased() } }

    func submit(_ received: RemoteCommand) async throws -> DirectCommandReceipt {
        guard received.device.lowercased() == device, projects.contains(received.project), (try? received.validate()) != nil else { return .invalid }
        var command = received
        // The session proves the owner; the rest of the app compares lowercase IDs.
        command.id = command.id.lowercased(); command.device = device; command.owner = owner; command.status = "pending"
        guard !log.contains(where: { $0.id == command.id }) else { return .duplicate }
        // A repeated heartbeat does no harm, and one every 30 seconds would only grow the journal.
        if !command.isPresenceHeartbeat {
            do { try await journal.begin(command) } catch RemoteFailure.duplicate { return .duplicate }
        }
        let row = Self.row(command)
        log.insert(row, at: 0)
        // A running command stays listed, however many come after it.
        while log.count > Self.commandLimit, let last = log.lastIndex(where: { $0.status != "pending" }) { log.remove(at: last) }
        saveLog(command)
        let previous = lastCommand
        lastCommand = Task {
            await previous?.value
            await run(command)
        }
        return .accepted(row)
    }

    /// The columns a client reads back; photos and answers are not kept.
    private static func row(_ command: RemoteCommand) -> RemoteCommand {
        var row = command
        row.photos = nil; row.settings = nil; row.answers = nil; row.attachment_ids = nil
        return row
    }

    private func saveLog(_ command: RemoteCommand) {
        guard !command.isPresenceHeartbeat else { return }
        let rows = log.map { row in
            var row = row
            row.text = String(row.text.prefix(Self.storedTextLimit))
            return row
        }
        do {
            try JSONEncoder().encode(rows).write(to: logFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        } catch {
            // The journal still refuses a repeat; only the result is lost after a restart.
            AppLog.remote.error("Direct command list not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func run(_ command: RemoteCommand) async {
        var result: String
        do { result = try await execute(command) } catch RemoteFailure.invalidCommand { result = "rejected" } catch {
            AppLog.remote.error("Direct command \(command.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            result = "uncertain"
        }
        AppLog.remote.notice("Direct command \(command.id, privacy: .public) (\(command.kind, privacy: .public)): \(result, privacy: .public)")
        if let index = log.firstIndex(where: { $0.id == command.id }) { log[index].status = result }
        saveLog(command)
        send(DirectEventsPacket(type: DirectEventsPacket.changed, payload: ["entity": "command", "device": device, "id": command.id, "status": result]), nil)
        publishNow()
    }

    private func execute(_ command: RemoteCommand) async throws -> String {
        guard let model else { throw RemoteFailure.invalidCommand }
        if command.kind == "restart" {
            // The same path as the menu's "Restart after tasks finish": it waits until every chat is idle.
            guard let requestRestart = model.mobileRemote.requestRestart else { throw RemoteFailure.invalidCommand }
            requestRestart()
            return "submitted"
        }
        var local: RemoteCommand
        do { local = try RemoteAttachmentInbox.materializePastedTexts(command) } catch { throw RemoteFailure.invalidCommand }
        if command.attachment_ids != nil {
            guard command.createsChat || model.chat(command.chat).map({
                $0.projectID.uuidString == command.project && ($0.takesMessages || command.kind == "send" && model.canRemoteSendToArchivedChat($0))
            }) == true else { throw RemoteFailure.invalidCommand }
            do {
                local = try await RemoteAttachmentInbox.receive(local) { [attachments] id, _, folder in try await attachments.deliver(id, to: folder) }
            } catch { throw RemoteFailure.invalidCommand }
            if let project = UUID(uuidString: command.project) { _ = await imagePreviews.received(text: local.text, project: project, chat: command.chat, originals: true) }
        }
        return try await model.executeDirectRemote(local)
    }

    // MARK: dangerous actions

    func listFolders(path: String?, allowExistingProjects: Bool) async -> Result<DirectFolderListResponse, DirectActionError> {
        await model?.listDirectFolders(path: path, allowExistingProjects: allowExistingProjects) ?? .failure(.unavailable)
    }
    func confirmDangerousAction(_ request: DirectConfirmRequest, sessionID: UUID) async -> Result<DirectConfirmResponse, DirectActionError> {
        await model?.confirmDirectDangerousAction(request, sessionID: sessionID) ?? .failure(.unavailable)
    }
    func executeDangerousAction(_ request: DirectExecuteActionRequest, sessionID: UUID) async -> Result<DirectExecuteActionResponse, DirectActionError> {
        guard let model else { return .failure(.unavailable) }
        let result = await model.executeDirectDangerousAction(request, sessionID: sessionID)
        if case .success = result {
            publishNow()
        }
        return result
    }

    // MARK: tabs

    func connected(_ peer: DirectEventsPeer) async {
        tabs.insert(peer.connection)
        if restart != nil { sendRestart(to: [peer.connection]) }
        if isDirty { requestPublication(delay: .zero) }
        updateServersWatch()
        sendServers(to: [peer.connection])
        if !isStopped, let recent = hostLoad.tabJoined() { sendHostLoad(recent, to: [peer.connection]) }
    }
    func disconnected(_ peer: DirectEventsPeer) async {
        tabs.remove(peer.connection); watched[peer.connection] = nil
        if voice?.connection == peer.connection { endVoice() }
        if tabs.isEmpty { hostLoad.stop() }
        updateServersWatch()
    }
    func bridgeConnected(_ connection: UUID) async {
        bridges.insert(connection)
        updateServersWatch()
        sendServers(to: [connection])
    }
    func bridgeDisconnected(_ connection: UUID) async {
        bridges.remove(connection)
        updateServersWatch()
    }

    func chatRoot(chat id: String) async -> String? {
        guard let chat = sharedChat(id), let project = model?.project(chat.projectID) else { return nil }
        return chat.workingDirectory(in: project)
    }
    func assistantVideoGuidesRoot() async -> String? { model.map { AssistantVideoGuideRunner.directory(dataRoot: $0.backupDataRoot).path } }
    func sshTarget() async -> DirectSSHTarget? {
        let target = await readSSHTarget()
        guard let host = target.host, let user = target.user else { return nil }
        return DirectSSHTarget(host: host, user: user, hostPublicKey: target.hostPublicKey)
    }

    private func sendRestart(to connections: Set<UUID>?) {
        send(DirectEventsPacket(type: DirectEventsPacket.restart, payload: ["device": device, "status": restart?.rawValue ?? "none"]), connections)
    }

    private func sendHostLoad(_ load: RemoteHostLoad, to connections: Set<UUID>) {
        send(DirectEventsPacket(type: DirectEventsPacket.live, payload: load.packet(device: device)), connections)
    }
    /// A tab may stay connected through a short sleep.
    func didWake() {
        if !tabs.isEmpty, !isStopped { hostLoad.start() }
    }

    /// Tells every open page why the Mac leaves, while its address still works.
    func announceStop(_ reason: RemoteHostStopReason) {
        hostLoad.stop()
        send(DirectEventsPacket(type: DirectEventsPacket.live, payload: reason.packet(device: device, at: WorkspaceModel.remoteTimestampFormatter.string(from: Date()))), nil)
    }

    func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) async {
        guard tabs.contains(peer.connection), packet.payload["device"]?.lowercased() == device else { return }
        if packet.type == DirectEventsPacket.voice { receiveVoice(packet.payload, from: peer.connection); return }
        guard packet.payload["kind"] == "watch" else {
            // A page of history may take a while; dictation of the same tab must not wait for it.
            Task { await answer(packet.payload, to: peer.connection) }
            return
        }
        guard let chat = packet.payload["chat"], sharedChat(chat) != nil else { watched[peer.connection] = nil; return }
        watched[peer.connection] = chat
        // The packets also answer the request, so the tab knows that the channel works.
        sentActivity[chat] = nil; sentWork[chat] = nil
        if let reply = replies[chat], let text = streamed[chat]?.last(where: { $0.id == reply.message })?.text { replies[chat]?.restart(run: nextRun(), text: text) }
        requestLive(chat, delay: .zero)
    }

    /// Sends the details of one object to the tab that asks. Invalid requests get no answer, like on the cloud channel.
    private func answer(_ packet: [String: String], to connection: UUID) async {
        guard let model, let kind = packet["kind"], let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64 else { return }
        let fields: [String: String]? = switch kind {
        case "work_detail": await workDetail(packet, model)
        case "queue_detail": queueDetail(packet, model)
        case let kind where MobileRemoteHost.chatDetailKinds.contains(kind): MobileRemoteHost.chatDetailAnswer(packet, model: model, projects: projects)
        case "skills_list": await skills(packet, model)
        case "archive_list", "archive_chat": await MobileRemoteHost.archiveAnswer(packet, phone: phone, model: model, projects: projects)
        case "backlog_cards": MobileRemoteHost.backlogCardsAnswer(packet, model: model, projects: projects)
        case "chat_history": await MobileRemoteHost.chatHistoryAnswer(packet, model: model, projects: projects)
        case "turn_detail": await MobileRemoteHost.turnDetailAnswer(packet, model: model, projects: projects)
        case "project_chats": MobileRemoteHost.projectChatsAnswer(packet, model: model, projects: projects)
        case "routine_detail": MobileRemoteHost.routineDetailAnswer(packet, model: model, projects: projects)
        case "backlog_detail", "overview_card_body": await MobileRemoteHost.overviewDetailAnswer(packet, model: model, projects: projects)
        default: nil
        }
        // The project may have left the shared ones while the answer was built.
        guard let fields, fields["chat"].flatMap(model.chat).map({ projects.contains($0.projectID.uuidString) }) != false else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req].merging(fields) { own, _ in own }
        send(DirectEventsPacket(type: DirectEventsPacket.live, payload: reply), [connection])
    }

    private func workDetail(_ packet: [String: String], _ model: WorkspaceModel) async -> [String: String]? {
        guard let chat = packet["chat"], sharedChat(chat) != nil, let target = packet["target"], let id = packet["id"], !id.isEmpty, id.count <= 200 else { return nil }
        var detail = RemoteWorkDetail(notFound: true)
        switch target {
        case "subagent":
            if let agent = model.subagents[chat]?.first(where: { $0.id == id }) { detail = .forSubagent(agent) }
        case "task":
            guard let task = model.backgroundTasks[chat]?.first(where: { $0.id == id }) else { break }
            var output: AgentTaskOutput?, problem: String?
            if task.hasOutput {
                do { output = try await model.taskOutput(threadID: chat, task: id) } catch {
                    problem = task.status == .running ? error.localizedDescription
                        : L10n.text("Вывод больше недоступен: процесс завершён.", "The output is no longer available: the process has ended.")
                }
            }
            detail = .forBackgroundTask(task, output: output, outputError: problem)
        case "coding_worker": detail = model.remoteCodingWorkerDetail(chat: chat, id: id)
        default: return nil
        }
        return ["chat": chat, "target": target, "id": id, "data": detail.encodedJSON()]
    }

    private func queueDetail(_ packet: [String: String], _ model: WorkspaceModel) -> [String: String]? {
        guard let chat = packet["chat"], sharedChat(chat) != nil, let id = packet["id"], !id.isEmpty, id.count <= 200 else { return nil }
        return ["chat": chat, "id": id, "data": RemoteQueuedMessageDetail(id: id, text: model.queue(for: chat).first { $0.id == id }?.text).encodedJSON()]
    }

    private func skills(_ packet: [String: String], _ model: WorkspaceModel) async -> [String: String]? {
        guard let requested = packet["project"], let id = UUID(uuidString: requested), projects.contains(id.uuidString), let path = model.project(id)?.path else { return nil }
        let agent = packet["agent"].flatMap { tag in model.agentIDs.first { model.profile($0)?.remoteAgent == tag } }
        let syntax = agent.flatMap { SkillSuggestions.syntax(for: $0.agent) } ?? .slash
        var fields = ["project": requested]
        fields["agent"] = agent.flatMap { model.profile($0)?.remoteAgent }
        fields["data"] = await Task.detached(priority: .utility) {
            RemoteSkillsList(SkillSuggestions.skills(syntax, projectPath: path), syntax: syntax).encodedJSON()
        }.value
        return fields
    }

    // MARK: dev servers

    private func updateServersWatch() {
        let isNeeded = !isStopped && !(tabs.isEmpty && bridges.isEmpty)
        guard isNeeded != (serversWatch != nil) else { return }
        if let serversWatch {
            serversMonitor.remove(serversWatch)
            self.serversWatch = nil; sentServers = nil
            return
        }
        let watch = AgentServersDirectWatch(attribute: { [weak self] in self?.attributed($0) }, scanned: { [weak self] in self?.serversScanned() })
        serversWatch = watch
        serversMonitor.add(watch)
    }

    private func serversScanned() {
        guard let serversWatch else { return }
        let servers = DirectDevServer.list(serversWatch.tracker)
        guard servers != sentServers else { return }
        sentServers = servers
        sendServers(to: nil)
        if !bridges.isEmpty { sendServers(to: bridges) }
    }
    private func sendServers(to connections: Set<UUID>?) {
        guard let sentServers, let data = try? DirectRemoteProtocol.encoder().encode(DirectServersUpdatedPayload(servers: sentServers)) else { return }
        send(DirectEventsPacket(type: DirectEventsPacket.serversUpdated, payload: ["device": device, "data": String(decoding: data, as: UTF8.self)]), connections)
    }

    /// Gives each server one chat of a shared project: the one its label names, else the last used one in the closest folder.
    private func attributed(_ servers: [AgentServer]) -> [AgentServersStabilityTracker.Attributed]? {
        guard let model else { return nil }
        guard !servers.isEmpty else { return [] }
        let shared = projects, chats = model.state.chats.filter { shared.contains($0.projectID.uuidString) }
        let labels = Dictionary(chats.compactMap { chat in chat.nativeSession.map { ($0.nativeID, chat.id) } }, uniquingKeysWith: { first, _ in first })
        var folders: [String: Chat] = [:]
        if servers.contains(where: { $0.record.chat.flatMap { labels[$0] } == nil }) {
            for chat in chats where chat.takesMessages {
                guard let folder = model.project(chat.projectID).map(chat.workingDirectory) else { continue }
                if folders[folder].map({ $0.updated < chat.updated }) ?? true { folders[folder] = chat }
            }
        }
        return servers.compactMap { server in
            if let chat = server.record.chat.flatMap({ labels[$0] }) { return .init(chat: chat, server: server, isLabelled: true) }
            guard let directory = server.directory else { return nil }
            // Of the folders that contain one directory, the longest path is the innermost.
            let closest = folders.filter { AgentServers.contains($0.key, directory) }.max { $0.key.count < $1.key.count }
            return closest.map { .init(chat: $0.value.id, server: server, isLabelled: false) }
        }
    }

    func devServers(refresh: Bool) async -> [DirectDevServer] {
        if refresh || sentServers == nil { await serversMonitor.refresh(force: true) }
        if let serversWatch { return DirectDevServer.list(serversWatch.tracker) }
        var tracker = AgentServersStabilityTracker()
        tracker.update(attributed(serversMonitor.servers) ?? [])
        return DirectDevServer.list(tracker)
    }

    func stopDevServer(chat: String, pid: Int32) async -> Bool {
        // A fresh scan: the PID may belong to another process by now.
        await serversMonitor.refresh(force: true)
        guard let found = attributed(serversMonitor.servers)?.first(where: { $0.chat == chat && $0.server.record.pid == pid }) else { return false }
        serversMonitor.stop(found.server)
        return true
    }

    // MARK: live text

    func observe(_ event: AgentEvent, thread: String?) {
        guard let thread, sharedChat(thread) != nil else { return }
        // Before `stream`, whose entry still has the streamed text when the final one arrives.
        followReply(event, thread: thread)
        stream(event, thread: thread)
        switch event.payload {
        case .item(let item) where item.kind == "activity": tools[thread] = String(TranscriptScrollView.activityHeadline(item.text).prefix(RemoteChat.activityLimit))
        case .item(let item) where item.kind != "user" && RemoteTurnHistory.isMessage(item): tools[thread] = nil
        case .started, .delta: tools[thread] = nil
        default: break
        }
        isDirty = true
        requestLive(thread)
        requestPublication()
    }

    private func nextRun() -> Int { liveRun += 1; return liveRun }

    private func followReply(_ event: AgentEvent, thread: String) {
        func text(_ id: String) -> String { streamed[thread]?.last { $0.id == id }?.text ?? "" }
        switch event.payload {
        case .delta(_, let id, let added):
            if replies[thread]?.message == id { replies[thread]?.append(added); return }
            endReply(thread, text: nil)
            replies[thread] = RemoteLiveReply(message: id, run: nextRun(), text: text(id) + added)
        case .item(let item):
            guard let reply = replies[thread] else { return }
            // Compared as bytes: equal strings can differ in Unicode normalization.
            endReply(thread, text: item.id == reply.message && !item.text.utf8.elementsEqual(text(item.id).utf8) ? item.text : nil)
        case .started, .completed: endReply(thread, text: nil)
        default: break
        }
    }
    /// `text` is the message's final text when it differs from the streamed one.
    private func endReply(_ thread: String, text: String?) {
        guard var reply = replies.removeValue(forKey: thread), watched.values.contains(thread) else { return }
        if let text { reply.restart(run: nextRun(), text: text) }
        endedReplies[thread, default: []] += reply.packets(finished: true)
    }

    private func stream(_ event: AgentEvent, thread: String) {
        var entries = streamed[thread] ?? []
        func stamp(_ date: Date?) -> String { WorkspaceModel.remoteTimestampFormatter.string(from: date ?? Date()) }
        switch event.payload {
        case .item(let item) where RemoteTurnHistory.isMessage(item):
            let at = stamp(item.timing?.completedAt ?? item.createdAt), duration = item.timing?.resolvedDurationSeconds
            if let index = entries.firstIndex(where: { $0.id == item.id }) {
                entries[index].text = item.text
                entries[index].origin = item.origin ?? entries[index].origin
                entries[index].at = item.timing != nil ? at : entries[index].at ?? at
                entries[index].duration = duration ?? entries[index].duration
            } else {
                entries.append(LiveMessage(id: item.id, role: item.kind, text: item.text, origin: item.origin, at: at, duration: duration))
            }
        case .delta(_, let id, let text):
            if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].text += text } else {
                entries.append(LiveMessage(id: id, role: "assistant", text: text, origin: nil, at: stamp(nil), duration: nil))
            }
        default: return
        }
        streamed[thread] = Array(entries.suffix(20))
    }

    private func requestLive(_ chat: String, delay: Duration? = nil) {
        guard watched.values.contains(chat) else { return }
        let isLong = (streamed[chat]?.last?.text.utf8.count ?? 0) > MobileRemoteHost.longLiveText
        liveWork.enqueue(delay: delay ?? (isLong ? MobileRemoteHost.longLiveInterval : MobileRemoteHost.liveInterval),
                         operation: { [weak self] in self?.sendLive() }, failure: { _ in })
    }

    private func sendLive() {
        guard let model else { return }
        let format = WorkspaceModel.remoteTimestampFormatter.string(from:), now = Date()
        for (chat, tabs) in Dictionary(grouping: watched.keys, by: { watched[$0] ?? "" }) {
            var packets = endedReplies[chat] ?? []
            packets += replies[chat]?.packets() ?? []
            var activity = ["kind": "activity", "turn": "", "text": "", "tool": "", "at": "", "stalledSince": "", "canRetryStuckTurn": ""]
            if let run = model.runs[chat], run.running, let turn = run.turnID {
                activity["turn"] = turn
                activity["text"] = String((tools[chat] ?? model.activity.statuses[chat] ?? "").prefix(RemoteChat.activityLimit))
                activity["tool"] = model.activity.turnProgress[chat].flatMap { $0.turnID == turn ? $0.activeToolTitle : nil }.map { String($0.prefix(140)) }
                activity["at"] = (model.turnStallClock.turns[chat]?.lastEventAt ?? model.runActivity(threadID: chat).1).map(format) ?? ""
                activity["canRetryStuckTurn"] = model.canRetryStuckTurn(chat) ? "1" : ""
                activity["stalledSince"] = model.activity.turnStalls[chat].map { format($0.since) } ?? ""
            }
            if sentActivity[chat] != activity { sentActivity[chat] = activity; packets.append(activity) }
            let work = RemoteLiveWork(
                subagents: RemoteSubagent.compact(model.subagents[chat] ?? [], stalled: model.stalledSubagents[chat] ?? [], now: now, formatDate: format),
                backgroundTasks: RemoteBackgroundTask.compact(model.backgroundTasks[chat] ?? [], stalled: model.activity.stalledBackgroundTasks[chat] ?? [], now: now, formatDate: format),
                codingWorkers: RemoteCodingWorker.compact(model.codingWorkersForDisplay(chatID: chat), formatDate: format))
            let data = work.isEmpty ? "" : work.encodedJSON() ?? ""
            if (sentWork[chat] ?? "") != data { sentWork[chat] = data; packets.append(["kind": "work", "data": data]) }
            for packet in packets {
                send(DirectEventsPacket(type: DirectEventsPacket.live, payload: packet.merging(["device": device, "chat": chat]) { own, _ in own }), Set(tabs))
            }
        }
        endedReplies = [:]
    }

    // MARK: dictation

    private func endVoice() {
        voice?.timeout?.cancel(); voice?.work?.cancel(); voice?.session?.cancel()
        voice = nil
    }

    private func allowsVoice(_ chat: String) -> Bool {
        if chat.hasPrefix("create:") { return UUID(uuidString: String(chat.dropFirst("create:".count))).map { projects.contains($0.uuidString) } == true }
        return sharedChat(chat).map { !$0.isScheduledRecord } == true
    }

    /// One dictation at a time for this Mac, tied to the tab that started it.
    private func receiveVoice(_ packet: [String: String], from connection: UUID) {
        guard let id = packet["id"], UUID(uuidString: id) != nil, let chat = packet["chat"], allowsVoice(chat) else { return }
        if packet["kind"] == "start" {
            guard voice == nil else { return }
            voice = Voice(id: id, connection: connection)
            voice?.timeout = Task { [weak self] in
                if (try? await Task.sleep(for: .seconds(610))) != nil { self?.endVoice() }
            }
            voice?.work = Task { [weak self] in await self?.dictate(id: id, chat: chat, connection: connection) }
            return
        }
        guard voice?.id == id, voice?.connection == connection else { return }
        let isNext = Int(packet["seq"] ?? "") == voice?.sequence
        switch packet["kind"] {
        case "audio":
            guard let session = voice?.session, isNext, let sequence = voice?.sequence, sequence < 30_000, let encoded = packet["audio"], encoded.count <= 32_768,
                  let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { endVoice(); return }
            voice?.sequence += 1
            session.send(audio: bytes)
        case "finish": if isNext { voice?.session?.finish() } else { endVoice() }
        case "cancel": endVoice()
        default: break
        }
    }

    private func dictate(id: String, chat: String, connection: UUID) async {
        func reply(_ kind: String, words: String? = nil, error: String? = nil) {
            var payload = ["device": device, "chat": chat, "id": id, "kind": kind]
            payload["words"] = words; payload["error"] = error
            send(DirectEventsPacket(type: DirectEventsPacket.voice, payload: payload), [connection])
        }
        // The ID comes from the tab and may be used again after an end; cancellation tells the two apart.
        func isCurrent() -> Bool { !Task.isCancelled && voice?.id == id }
        switch await dictation() {
        case .failure(let failure):
            guard isCurrent() else { return }
            reply("ended", error: failure.message)
        case .success(let session):
            guard isCurrent() else { session.cancel(); return }
            voice?.session = session
            reply("ready")
            for await event in session.events {
                guard isCurrent() else { return }
                switch event {
                case .transcript(let words, let final): reply(final ? "final" : "partial", words: words)
                case .ended(let reason): reply("ended", error: reason)
                }
            }
        }
        if isCurrent() { endVoice() }
    }
}

// MARK: live services

extension DirectRemoteHost.Dependencies {
    @MainActor static var live: Self {
        let auth = DirectRemoteAuth(), attachments = DirectAttachmentsHandler()
        return Self(
            auth: auth, attachments: attachments, server: DirectRemoteServer(auth: auth, attachments: attachments), serveManager: TailscaleServeManager(),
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
