import Foundation
import SwiftUI
import AppCore
import AppTranscript
import AgentContract
import Combine
import IOKit.pwr_mgt
import IOKit.ps
import SwitchboardShared
import UniformTypeIdentifiers

@MainActor final class MobileRemoteHost: ObservableObject {
    let push = MobilePushCenter()
    @Published var pushEnabled = false { didSet { pushConfigChanged() } }
    @Published var pushDetail = false { didSet { push.detail = pushDetail; saveConfig() } }
    @Published var pushOnlyAway = true { didSet { push.onlyAway = pushOnlyAway; saveConfig() } }
    private var pushSetup: Task<Void, Never>?
    @Published var url = ""
    @Published var key = ""
    @Published var email = ""
    @Published var password = ""
    /// Originals are always accepted; the cloud takes them when `attachmentsReady`.
    let attachmentsEnabled = true
    /// `RemoteAPI.attachmentSchemaVersion`, at most the version this build supports.
    private var attachmentSchemaVersion = 0
    private var attachmentsReady: Bool { attachmentSchemaVersion > 0 }
    private var projects: Set<String> { model?.state.remoteProjectIDs ?? [] }
    /// Without a phone around, model changes reach the cloud at most once per `quietIntervalMinutes`; a phone that
    /// appears (or a command it sends) opens an active window with the usual one-second cadence.
    @Published var quietPublishing = true {
        didSet {
            guard quietPublishing != oldValue else { return }
            saveConfig()
            if !quietPublishing, !stopping { requestPublication() }
        }
    }
    @Published var quietIntervalMinutes = MobileRemoteHost.defaultQuietIntervalMinutes {
        didSet {
            guard quietIntervalMinutes != oldValue else { return }
            saveConfig()
            // Only a waiting change has a wait to shorten; the time it already waited counts.
            guard quietIntervalMinutes < oldValue, !stopping, enabled, !sleeping, connectionState == .connected,
                  pendingPublicationSince != nil, quietPublishing, !phoneActive() else { return }
            enqueuePublication(delay: remainingQuietDelay())
        }
    }
    @Published private(set) var enabled = false
    @Published private(set) var transitioning = false
    /// Any new status clears the failure mark; `fail` sets it again.
    @Published private(set) var status = "" { didSet { statusFailed = false } }
    /// The status text reports an error rather than progress.
    @Published private(set) var statusFailed = false
    @Published private(set) var connectionState: RemoteConnectionState = .stopped
    /// The Supabase session is gone; only the user's email and password bring access back.
    @Published private(set) var needsReauth = false
    /// The last attempt to enable access failed before the channel started.
    @Published private(set) var startupFailed = false
    /// Access should be on but will not come back by itself. Reconnects and a lost network are not problems.
    var showsProblemIndicator: Bool {
        guard active else { return false }
        return needsReauth || startupFailed || connectionState == .authenticationRequired || connectionState == .failed
    }
    /// Pauses before the repeated attempts to restore access after a transient launch failure.
    private static let restoreRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60)]
    private var restoreRetryTask: Task<Void, Never>?
    /// The last `enable` failed for a reason that can pass by itself (locked Keychain, network).
    private var startupFailureIsTransient = false
    private var realtime: RemoteRealtime?
    private var voiceID: String?
    private var voiceSession: (any DictationSession)?
    private var voiceTask: Task<Void, Never>?
    private var voiceTimeout: Task<Void, Never>?
    private var voiceSequence = 0

    private func endVoice() {
        voiceID = nil
        voiceTimeout?.cancel(); voiceTask?.cancel(); voiceSession?.cancel()
        voiceSession = nil; voiceTask = nil; voiceTimeout = nil
    }

    static func allowsNewChatVoice(_ chatID: String, enabledProjects: Set<String>, publishedProjects: [RemoteProject]) -> Bool {
        guard chatID.hasPrefix("create:") else { return false }
        let projectID = String(chatID.dropFirst("create:".count))
        guard !projectID.isEmpty else { return false }
        return enabledProjects.contains(where: { $0.caseInsensitiveCompare(projectID) == .orderedSame })
            && publishedProjects.contains(where: { $0.id.caseInsensitiveCompare(projectID) == .orderedSame })
    }

    private func allowsVoice(chatID: String) -> Bool {
        if chatID.hasPrefix("create:") {
            return Self.allowsNewChatVoice(chatID, enabledProjects: projects, publishedProjects: lastPublished?.projects ?? [])
        }
        guard let chat = model?.chat(chatID), chat.takesMessages,
              projects.contains(chat.projectID.uuidString),
              let published = lastPublished?.chats.first(where: { $0.id == chatID }), published.readOnly != true else { return false }
        return true
    }

    private func receiveVoice(_ packet: [String: String]) {
        guard enabled, !sleeping, packet["device"] == device, let id = packet["id"], UUID(uuidString: id) != nil,
              let channel = realtime, let chatID = packet["chat"],
              allowsVoice(chatID: chatID) else { return }
        var reply = ["device": device, "chat": chatID, "id": id]
        switch packet["kind"] {
        case "start" where voiceID == nil:
            voiceID = id; voiceSequence = 0
            voiceTimeout = Task { [weak self] in
                if (try? await Task.sleep(for: .seconds(610))) != nil { self?.endVoice() }
            }
            voiceTask = Task {
                let result = await AgentIntegrationFactory.dictationSession(project: nil, branch: nil)
                switch result {
                case .failure(let failure):
                    guard voiceID == id, !Task.isCancelled else { return }
                    reply["kind"] = "ended"; reply["error"] = failure.message
                    try? await channel.sendVoice(reply)
                case .success(let session):
                    guard voiceID == id, !Task.isCancelled else { session.cancel(); return }
                    voiceSession = session
                    do {
                        reply["kind"] = "ready"
                        try await channel.sendVoice(reply)
                        for await event in session.events {
                            guard voiceID == id, !Task.isCancelled else { break }
                            switch event {
                            case .transcript(let words, let final):
                                reply["kind"] = final ? "final" : "partial"; reply["words"] = words
                            case .ended(let reason):
                                reply["kind"] = "ended"; reply["words"] = nil; reply["error"] = reason
                            }
                            try await channel.sendVoice(reply)
                        }
                    } catch { }
                }
                if voiceID == id { endVoice() }
            }
        case "audio" where voiceID == id:
            guard let session = voiceSession, Int(packet["seq"] ?? "") == voiceSequence, voiceSequence < 30000,
                  let encoded = packet["audio"], encoded.count <= 32768,
                  let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { endVoice(); return }
            voiceSequence += 1; session.send(audio: bytes)
        case "finish" where voiceID == id:
            if Int(packet["seq"] ?? "") == voiceSequence { voiceSession?.finish() } else { endVoice() }
        case "cancel" where voiceID == id: endVoice()
        default: break
        }
    }
    private let publication = RemoteEventWork()
    /// When the oldest change of the waiting publication was requested; nil when none waits.
    private var pendingPublicationSince: Date?
    /// A change arrived while a new connection published its first snapshot, which may not contain it.
    private var dirtyWhileSyncing = false
    /// Replaced by tests, like `publishOverride`.
    private var now: () -> Date = Date.init
    private var publishOverride: (@MainActor (PublishMode) async throws -> Void)?
    private let commandWork = RemoteEventWork()
    private var modelChanges: AnyCancellable?
    private weak var model: WorkspaceModel?
    private var lastPublished: RemoteSnapshot?
    private var lastPublishedDevice: String?
    /// Monotonic counter bumped on every publish start, reconnect, disable, or device change so stale network ACKs
    /// cannot overwrite newer published state.
    private(set) var publishGeneration: UInt64 = 0
    private nonisolated static let webWorkQueue = DispatchQueue(label: AppIdentity.bundleID + ".mobile-remote-web", qos: .utility)
    struct WebMessageInput: Equatable, Sendable {
        var id: String
        var role: String
        var text: String
        var turnID: String?
        var origin: MessageOrigin?
        var at: String?
        var duration: Int?
    }
    private struct WebMessageDigest: Equatable, Sendable {
        var seq: Int
        var hash: Int
    }
    private struct WebChatCacheKey: Equatable, Sendable {
        var limit: Int
        var projectID: UUID
        var nativeSession: AgentSessionReference?
        var allowedRootPaths: [String]
        var attachmentsEnabled: Bool
        var attachmentsReady: Bool
        var webImagesReady: Bool
        var videosReady: Bool
        var previousSeqs: [String: Int]
        var stored: [WebMessageInput]
        var live: [WebMessageInput]
        var slideRevision: UInt64
    }
    private struct WebChatCacheEntry: Sendable {
        var key: WebChatCacheKey
        var messages: [RemoteWebMessage]
        var current: [String: WebMessageDigest]
    }
    private var liveMessages: [String: [RemoteMessage]] = [:]
    /// Thread ID -> readable current tool call of its running turn.
    private var liveActivity: [String: String] = [:]
    /// Thread ID -> the message its agent is writing now. While `keepsLiveTextLocal`, the cloud gets it once, when it ends.
    private var replies: [String: RemoteLiveReply] = [:]
    /// Thread ID -> last packets of messages that ended since the last sending.
    private var endedReplies: [String: [[String: String]]] = [:]
    /// Thread ID -> the activity packet the phones have.
    private var sentActivity: [String: [String: String]] = [:]
    /// Thread ID -> last JSON payload of sub-agents and background tasks sent over the live channel.
    private var sentWork: [String: String] = [:]
    /// Phone -> the chat it shows; counts only while that phone is present.
    private var phoneChats: [String: String] = [:]
    /// Grows across app launches too, so a phone never takes a new launch's text for an old run.
    private var liveRun = Int(Date().timeIntervalSince1970 * 1000)
    private let liveWork = RemoteEventWork()
    private(set) lazy var hostLoad = HostLoadBroadcaster(
        canSend: { [weak self] in
            guard let self, enabled, !sleeping, !stopping, let realtime else { return false }
            return hasListeners(realtime)
        },
        queue: { [weak self] in self?.model?.verificationObserver.hostLoadQueue ?? .init() },
        now: { [weak self] in self?.now() ?? Date() },
        send: { [weak self] in await self?.sendHostLoad($0) })
    /// Tests replace what the Mac reports.
    var sampleHostLoad: @Sendable () -> HostLoadSampler.Sample? {
        get { hostLoad.sample }
        set { hostLoad.sample = newValue }
    }
    private var workspaceObservers: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private var sleeping = false
    /// `disable` is running: nothing new is queued while it sends the last pending change.
    private var stopping = false
    private var flushTask: Task<Void, Never>?
    /// The cloud schema accepts answers, queued and interrupt-and-send messages; checked on every subscription.
    private var interactionsReady = false
    /// The cloud schema carries web chats (`WebChats`); checked on every subscription.
    private var webReady = false
    private var webImagesReady = false
    /// The schema takes videos from the Mac (`remote_video_version`).
    private var videosReady = false
    /// The schema takes `control` commands and a project list only when it changed (`remote_overview_version`).
    private var overviewReady = false
    /// The app restart shown to phones; `WorkspaceModel.restartRequested` and `AppRestartController` set it.
    var restart: RemoteRestart? {
        didSet {
            guard restart != oldValue else { return }
            realtime?.restart = restart
            AppLog.remote.notice("Restart shown to phones: \(self.restart?.rawValue ?? "none", privacy: .public), phone present: \(self.phonePresent, privacy: .public)")
        }
    }
    /// Set by the app delegate: queues the idle-time restart (`AppRestartController.enqueueRestart`).
    var requestRestart: (() -> Void)?
    private let imagePreviews = RemoteGeneratedImagePreviews()
    /// Chat ID -> full text of messages streamed while the chat is not open on the desktop.
    private var webLive: [String: [(id: String, role: String, text: String, origin: MessageOrigin?, at: String?, duration: Int?)]] = [:]
    /// Chat ID -> what this subscription uploaded: message ID -> order number and content hash, and the last activity.
    private var webPublished: [String: (messages: [String: WebMessageDigest], active: Date)] = [:]
    /// Chat ID -> cached prepared `publishWeb` messages and hashes, invalidated on input or slide-archive changes.
    private var webPublishCache: [String: WebChatCacheEntry] = [:]
    /// Web chats the cloud held when this subscription started; the ones no longer shown are removed once.
    private var webCloud: Set<String> = []
    /// Chats whose full text the cloud refused in this subscription. They keep their clipped snapshot text, and the
    /// refusal never holds back the snapshot, which carries approvals and questions.
    private var webRejected: Set<String> = []
    private var api: RemoteAPI?
    private var apiURL = ""
    private var apiKey = ""
    private let makeClient: (String, String) throws -> RemoteAPI
    private var assertion: IOPMAssertionID = 0
    /// Keeps App Nap from throttling the heartbeat while the display is off. The system may still sleep when idle.
    private(set) var activity: (any NSObjectProtocol)?
    private let configFile: URL
    private let setupFile: URL
    private let journal = RemoteJournal(file: Locations.root.appendingPathComponent("mobile-remote-journal.json"))
    private var device = UUID().uuidString.lowercased()
    /// Whether access should come back on the next launch: set by enabling, cleared only when the user turns it off.
    @Published private(set) var active = false
    /// A phone is tracked in the channel right now.
    private(set) var phonePresent = false
    /// End of the active window opened by the last phone presence or command; nil when none was seen.
    private(set) var phoneActiveUntil: Date?
    private struct Config: Codable {
        var url: String; var key: String; var device: String
        /// Written for older builds, where it was a choice of the user. A stored value is ignored.
        var attachmentsEnabled: Bool?
        var active: Bool?
        var quietPublishing: Bool?; var quietIntervalMinutes: Int?
        var pushEnabled: Bool?; var pushDetail: Bool?; var pushOnlyAway: Bool?
    }
    init(setupFile: URL = Locations.root.appendingPathComponent("mobile-setup.json"),
         configFile: URL = Locations.root.appendingPathComponent("mobile-remote.json"),
         makeClient: @escaping (String, String) throws -> RemoteAPI = { try RemoteAPI(url: $0, key: $1) }) {
        self.setupFile = setupFile
        self.configFile = configFile
        self.makeClient = makeClient
        if let data = try? Data(contentsOf: configFile), let config = try? JSONDecoder().decode(Config.self, from: data) {
            url = config.url; key = config.key; device = config.device
            active = config.active ?? true
            pushEnabled = config.pushEnabled ?? false; pushDetail = config.pushDetail ?? false
            pushOnlyAway = config.pushOnlyAway ?? true
            push.detail = pushDetail; push.onlyAway = pushOnlyAway
            quietPublishing = config.quietPublishing ?? true
            quietIntervalMinutes = Self.quietIntervalChoices.contains(config.quietIntervalMinutes ?? 0)
                ? config.quietIntervalMinutes! : Self.defaultQuietIntervalMinutes
        }
    }
    private func saveConfig() {
        do {
            try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(currentConfig()).write(to: configFile, options: .atomic)
        } catch { fail(error.localizedDescription) }
    }
    private func currentConfig() -> Config {
        Config(url: url, key: key, device: device, attachmentsEnabled: attachmentsEnabled, active: active,
               quietPublishing: quietPublishing, quietIntervalMinutes: quietIntervalMinutes,
               pushEnabled: pushEnabled, pushDetail: pushDetail, pushOnlyAway: pushOnlyAway)
    }
    private func fail(_ message: String) {
        status = message; statusFailed = true
    }
    // Called once from app boot, so tests and background model instances never connect.
    func restoreOnLaunch(model: WorkspaceModel) async {
        guard active, !url.isEmpty, !key.isEmpty else { return }
        await enable(model: model)
        scheduleRestoreRetry(model: model)
    }
    private var shouldRetryRestore: Bool {
        !enabled && !needsReauth && active && startupFailureIsTransient
    }
    private func scheduleRestoreRetry(model: WorkspaceModel) {
        guard shouldRetryRestore else { return }
        let url = url, key = key
        restoreRetryTask?.cancel()
        restoreRetryTask = Task { [weak self, weak model] in
            for delay in Self.restoreRetryDelays {
                do { try await Task.sleep(for: delay) } catch { return }
                // Stop when the user edits the connection in Settings: a retry must not use half-typed values.
                guard let self, let model, shouldRetryRestore, self.url == url, self.key == key, password.isEmpty else { return }
                AppLog.remote.notice("Remote access: retrying after a failed launch")
                await enable(model: model)
            }
        }
    }
    private func cancelRestoreRetry() { restoreRetryTask?.cancel(); restoreRetryTask = nil }
    // Disabling access stops transport, not authentication. Reuse the actor so
    // re-enabling does not reread Keychain or race a second token refresh.
    func connectionClient() throws -> RemoteAPI {
        if let api, apiURL == url, apiKey == key { return api }
        api = nil
        let client = try makeClient(url, key)
        api = client; apiURL = url; apiKey = key
        return client
    }
    // Model construction also happens in tests and background contexts. Only the
    // settings UI consumes the installer handoff.
    func prepareConnection() {
        guard !enabled, !transitioning else { return }
        do {
            if let setup = try RemoteSetup.consume(setupFile) {
                url = setup.url; key = setup.key; email = setup.email; password = setup.password
                status = L10n.text("Подключение подготовлено. Включите доступ.", "Connection prepared. Enable access.")
            }
        } catch { fail(error.localizedDescription) }
    }
    func enable(model: WorkspaceModel) async {
        guard !enabled, !transitioning else { return }
        transitioning = true
        startupFailureIsTransient = false
        defer { transitioning = false }
        do {
            let client = try connectionClient()
            if !password.isEmpty { try await client.signIn(email: email, password: password); password = "" }
            _ = try await client.owner()
            // The user turned access off while a launch retry was running.
            guard !Task.isCancelled else { return }
            active = true
            try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(currentConfig()).write(to: configFile, options: .atomic)
            api = client; self.model = model; enabled = true
            clearProblem()
            invalidatePublishState()
            let channel = RemoteRealtime(role: "mac", device: device, credentials: { try await client.realtimeCredentials() }) { [weak self] in
                try await client.checkRealtimeSchema()
                guard let self, self.enabled, !self.sleeping else { throw CancellationError() }
                // A new subscription always reconciles current local state and uploads web chats in full again.
                self.invalidatePublishState()
                async let attachments = client.attachmentSchemaVersion()
                async let interactions = (try? await client.supportsInteractions()) ?? false
                async let web = (try? await client.supportsWeb()) ?? false
                async let webImages = (try? await client.supportsWebImages()) ?? false
                async let videos = client.videoSchemaReady()
                async let overview = (try? await client.supportsOverview()) ?? false
                self.attachmentSchemaVersion = min(await attachments, 2)
                self.interactionsReady = await interactions
                self.webReady = await web
                self.webImagesReady = await webImages
                self.videosReady = await videos
                self.overviewReady = await overview
                self.webCloud = self.webReady ? Set(try await client.webChats(device: self.device)) : []
                try await self.publishCurrent(mode: .sync)
            }
            channel.restart = restart
            attach(channel)
            channel.onVoice = { [weak self] in self?.receiveVoice($0) }
            channel.onState = { [weak self] in self?.connectionChanged($0) }
            channel.onError = { [weak self] in self?.connectionFailed($0) }
            channel.onChange = { [weak self] event in
                guard let self, event.device.lowercased() == device.lowercased(), event.entity == "command" else { return }
                // Finishing/rejecting an earlier command can unblock a queued send.
                requestCommands()
            }
            let transcriptChanges = model.transcript.objectWillChange.filter { [weak self] _ in self?.transcriptOnlyExtendsLiveReply != true }
            let backlogChanges = model.autonomyBacklogGrooming.objectWillChange
                .merge(with: model.autonomyBacklogExecutor.objectWillChange, model.backlogStore.objectWillChange)
            let verificationChanges = model.verificationObserver.$snapshots.dropFirst().removeDuplicates().map { _ in () }
            modelChanges = model.changes.merge(with: transcriptChanges.map { _ in () }, model.overviewChanges, backlogChanges.map { _ in () }, verificationChanges).sink { [weak self] _ in
                self?.requestLiveForWatchedWork()
                self?.requestPublication()
            }
            observePowerAndSleep()
            updateSleepAssertion()
            updateActivity()
            channel.start()
            configurePush()
            cancelRestoreRetry()
        } catch {
            password = ""
            AppLog.remote.error("Remote access not enabled: \(Self.logSummary(error), privacy: .public)")
            startupFailed = true
            startupFailureIsTransient = RemoteRealtime.terminalState(for: error) == nil
            if case RemoteFailure.signedOut = error { needsReauth = true }
            fail(error.localizedDescription)
        }
    }
    private func clearProblem() { needsReauth = false; startupFailed = false }
    /// Codes and type names only: error descriptions can carry addresses or account data.
    static func logSummary(_ error: Error) -> String {
        if let failure = error as? RemoteFailure { return "RemoteFailure.\(failure)" }
        if let error = error as? URLError { return "URLError \(error.code.rawValue)" }
        return String(describing: type(of: error))
    }
    func connectionChanged(_ value: RemoteConnectionState) {
        if value != .connected { endVoice() }
        connectionState = value; status = value.text
        if value == .connected { statusFailed = false; clearProblem() }
        else if value == .failed || value == .authenticationRequired { statusFailed = true }
        if value == .authenticationRequired { needsReauth = true }
        AppLog.remote.notice("Remote connection: \(String(describing: value), privacy: .public)")
        if value == .connecting { cancelPublication() }
        let missedChange = dirtyWhileSyncing
        dirtyWhileSyncing = false
        if value == .connected {
            // The connection has just published the current state.
            if phonePresent || missedChange { requestPublication(immediate: true) }
            requestCommands()
            // Phones may name their chats while this connection still synchronizes.
            for chat in Set(phoneChats.values) { restartLive(chat) }
            // The packet channel may still be joining; the loop then sends on a later turn.
            if realtime?.presence.livePhones.isEmpty == false { hostLoad.start() }
        } else { hostLoad.stop() }
    }
    func connectionFailed(_ error: Error) {
        AppLog.remote.error("Remote channel error: \(error.localizedDescription, privacy: .public)")
        fail(error.localizedDescription)
    }
    private func attach(_ channel: RemoteRealtime) {
        realtime = channel
        var live = channel.presence.livePhones
        channel.onEvent = { event in
            switch event {
            case .connected(let attempt):
                AppLog.remote.notice("Remote channel connected, attempt \(attempt, privacy: .public)")
            case .disconnected(let reason):
                AppLog.remote.notice("Remote channel disconnected: \(reason.rawValue, privacy: .public)")
            case .lateHeartbeat(let expected, let actual):
                AppLog.remote.notice("Remote heartbeat late: expected after \(expected, format: .fixed(precision: 1), privacy: .public) s, ran after \(actual, format: .fixed(precision: 1), privacy: .public) s")
            case .networkChanged(let available, let routeChanged):
                AppLog.remote.notice("Remote network changed: available \(available, privacy: .public), route changed \(routeChanged, privacy: .public)")
            }
        }
        channel.onLive = { [weak self] in self?.receiveLive($0) }
        channel.onPresence = { [weak self] peers in
            guard let self else { return }
            notePhonePresence(!peers.phones.isEmpty)
            // A phone may name its chat before its Presence arrives.
            for phone in peers.livePhones.subtracting(live) { if let chat = phoneChats[phone] { restartLive(chat) } }
            updateHostLoad(joined: !peers.livePhones.subtracting(live).isEmpty)
            live = peers.livePhones
            if phonePresent { requestPublication(immediate: true) }
        }
    }
    private func updateHostLoad(joined: Bool) {
        guard enabled, !sleeping, !stopping, realtime?.presence.livePhones.isEmpty == false else { hostLoad.stop(); return }
        guard joined, let recent = hostLoad.tabJoined() else { return }
        Task { await sendHostLoad(recent) }
    }
    func sendHostLoadNow() async { await hostLoad.sendNow() }
    private func sendHostLoad(_ load: RemoteHostLoad) async {
        guard enabled, !sleeping, !stopping, let realtime, realtime.canSendPackets else { return }
        // The next one follows in a few seconds.
        try? await realtime.sendLive(load.packet(device: device))
    }
    private func pushConfigChanged() {
        saveConfig()
        configurePush()
    }
    func configurePush() {
        pushSetup?.cancel(); push.reset()
        guard enabled, pushEnabled, let api else { return }
        push.valid = { [weak self] event in
            guard let self, let model, let id = event.chat,
                  let chat = model.chat(id) else { return false }
            return enabled && pushEnabled && !chat.isArchived && projects.contains(chat.projectID.uuidString)
        }
        push.badge = { [weak self] in
            guard let self, let model else { return 0 }
            // The number the web client shows on its icon for the same Mac.
            return model.remoteWaitingCount(projects)
        }
        push.detail = pushDetail; push.onlyAway = pushOnlyAway
        pushSetup = Task { guard !Task.isCancelled else { return }; await push.enable(api: api, mac: device) }
    }
    func postPush(thread: String, id: String, subject: PushSubject, text: String? = nil) {
        guard enabled, pushEnabled, let model,
              let chat = model.chat(thread), !chat.isArchived,
              projects.contains(chat.projectID.uuidString),
              let project = model.project(chat.projectID) else { return }
        push.post(PushEvent(id: id, subject: subject, chat: thread, project: project.name,
                            chatTitle: chat.title, text: text, created: Date()))
    }
    func postHostHealthPush(id: String, crashes: Int, fixture: String?) {
        guard enabled, pushEnabled else { return }
        push.post(PushEvent(id: id, subject: .hostHealth(crashes: crashes, fixture: fixture),
                            chat: nil, project: AppIdentity.displayName, created: Date()))
    }
    func withdrawPushChat(_ chat: String) {
        guard let model else { return }
        let events = Set(model.pending.filter { $0.threadID == chat }.map(\.id))
            .union(model.settingsProposals.filter { $0.requestingChat(in: model.state.chats)?.id == chat }
                .map { WorkspaceModel.settingsProposalNoticeID($0.id) })
            .union(model.attention.items.filter { $0.threadID == chat }.map { PushEvent.attentionID($0.id) })
        push.withdraw(events: events, chats: [chat])
    }
    var lastPublishedSnapshot: RemoteSnapshot? { lastPublished }
    var webPublishCacheCount: Int { webPublishCache.count }

    /// Forces a full reconcile on reconnect, disable, or device change and invalidates any in-flight publish ACK.
    func invalidatePublishState(clearWebCache: Bool = true) {
        publishGeneration &+= 1
        lastPublished = nil
        lastPublishedDevice = nil
        webPublished = [:]
        webRejected = []
        if clearWebCache { webPublishCache = [:] }
    }

    func attachForTesting(model: WorkspaceModel, api: RemoteAPI, device: String? = nil, webReady: Bool = true,
                          attachmentsReady: Bool = false, attachmentSchemaVersion: Int? = nil, interactionsReady: Bool = true, webImagesReady: Bool = true,
                          overviewReady: Bool = false, realtime: RemoteRealtime? = nil,
                          connectionState: RemoteConnectionState = .stopped, now: (() -> Date)? = nil,
                          publishOverride: (@MainActor (PublishMode) async throws -> Void)? = nil) {
        if let realtime { attach(realtime) }
        if let device, device != self.device {
            self.device = device
            invalidatePublishState()
        }
        self.model = model
        self.api = api
        self.enabled = true
        self.sleeping = false
        self.connectionState = connectionState
        if let now { self.now = now }
        self.publishOverride = publishOverride
        self.webReady = webReady
        self.attachmentSchemaVersion = attachmentSchemaVersion ?? (attachmentsReady ? 1 : 0)
        self.interactionsReady = interactionsReady
        self.webImagesReady = webImagesReady
        self.overviewReady = overviewReady
    }

    var hasPendingPublication: Bool { publication.hasPendingWork }

    func publishCurrentNow() async throws {
        try await publishCurrent(mode: .sync)
    }

    /// Why a snapshot is written; goes to the log.
    enum PublishMode: String { case sync, active, quiet, flush }
    /// `superseded`: a newer publication, a reconnect or a stop took over before the snapshot was sent.
    private enum PublishOutcome: String { case sent, unchanged, superseded }

    private func canContinuePublish(generation: UInt64, allowWhileStopping: Bool) -> Bool {
        generation == publishGeneration && enabled && (allowWhileStopping || !sleeping)
    }

    /// `allowWhileStopping` lets the last flush run after the Mac announced its sleep.
    @discardableResult
    private func publishCurrent(mode: PublishMode, allowWhileStopping: Bool = false) async throws -> PublishOutcome {
        guard canContinuePublish(generation: publishGeneration, allowWhileStopping: allowWhileStopping),
              let model, let api else { throw CancellationError() }
        if lastPublishedDevice != nil && lastPublishedDevice != device {
            invalidatePublishState()
        }
        publishGeneration &+= 1
        let generation = publishGeneration
        let targetDevice = device
        var snapshot = await model.remoteSnapshot(projects: projects)
        let previousPublished = lastPublishedDevice == targetDevice ? lastPublished : nil
        let keepsLocal = keepsLiveTextLocal
        // Chat -> the message that stays out of this publication because its agent still writes it.
        let unfinished = keepsLocal ? replies.filter { reply in snapshot.chats.contains { $0.id == reply.key && $0.running } }.mapValues(\.message) : [:]
        try Task.checkCancellation()
        guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return .superseded }
        for index in snapshot.chats.indices {
            let chat = snapshot.chats[index].id
            if attachmentsEnabled, let record = model.chat(chat),
               let project = model.project(record.projectID) {
                let jobs = await RemoteAttachmentInbox.loadStatuses(project: project.id, root: record.workingDirectory(in: project), chat: chat)
                try Task.checkCancellation()
                guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return .superseded }
                snapshot.chats[index].audioJobs = jobs.isEmpty ? nil : jobs
            }
            // Off-screen streaming events are not in the selected desktop transcript.
            if chat != model.chatID, let live = liveMessages[chat] {
                var messages = snapshot.chats[index].messages
                for item in live {
                    if let i = messages.firstIndex(where: { $0.id == item.id }) { messages[i] = item }
                    else { messages.append(item) }
                }
                snapshot.chats[index].messages = Array(messages.suffix(20))
            }
            if let message = unfinished[chat], let i = snapshot.chats[index].messages.firstIndex(where: { $0.id == message }) {
                if let old = previousPublished?.chats.first(where: { $0.id == chat })?.messages.first(where: { $0.id == message }) {
                    snapshot.chats[index].messages[i] = old
                } else { snapshot.chats[index].messages.remove(at: i) }
            }
        }
        // Snapshots remain bounded even when several chats contain generated images.
        var imageBudget = 512 * 1024
        for index in snapshot.chats.indices {
            let chat = model.chat(snapshot.chats[index].id)
            let projectRecord = chat.flatMap { model.project($0.projectID) }
            let imageAccess: (roots: [URL], baseDirectory: URL?) = chat.map { allowedImageRoots(for: $0, project: projectRecord) } ?? (roots: [], baseDirectory: nil)
            let session = chat?.nativeSession
            let scope = attachmentsEnabled && attachmentsReady ? chat.map { $0.projectID.uuidString + "/" + $0.id } : nil
            for messageIndex in snapshot.chats[index].messages.indices.reversed() {
                let message = snapshot.chats[index].messages[messageIndex]
                let previews: RemoteGeneratedImagePreviews.Result
                if message.role == "user", let project = UUID(uuidString: snapshot.chats[index].project) {
                    previews = await imagePreviews.received(text: message.text, project: project, chat: snapshot.chats[index].id,
                                                            originals: attachmentsEnabled,
                                                            allowedRoots: imageAccess.roots, baseDirectory: imageAccess.baseDirectory)
                } else if message.role == "assistant" {
                    previews = await imagePreviews.previews(text: message.text, session: session, scope: scope,
                                                            allowedRoots: imageAccess.roots, baseDirectory: imageAccess.baseDirectory,
                                                            maxCount: 4, maxPerImageBytes: 64 * 1024)
                } else { continue }
                try Task.checkCancellation()
                guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return .superseded }
                let bytes = previews.images.reduce(0) { $0 + $1.data.utf8.count }
                if !previews.images.isEmpty, bytes <= imageBudget {
                    snapshot.chats[index].messages[messageIndex].images = previews.images
                    imageBudget -= bytes
                } else if !previews.images.isEmpty {
                    snapshot.chats[index].messages[messageIndex].imageError = true
                }
                if previews.failed { snapshot.chats[index].messages[messageIndex].imageError = true }
            }
        }
        for index in snapshot.projects.indices {
            snapshot.projects[index].attachmentVersion = attachmentsReady && attachmentsEnabled ? attachmentSchemaVersion : nil
            snapshot.projects[index].canUseWeb = webReady ? true : nil
            if !webReady { snapshot.projects[index].canSearchChats = nil }
            // Without that schema every update would carry it again.
            if !overviewReady { snapshot.projects[index].overview = nil }
            // The command that starts it is a `control` command, which that schema brings.
            if !overviewReady { snapshot.projects[index].canStartCoordinator = nil }
            if !overviewReady { snapshot.projects[index].accountLimits?.canRefresh = nil }
            if !overviewReady { snapshot.projects[index].backupStatus?.canControl = nil }
            if !overviewReady { snapshot.projects[index].turnProgressAutoSummary = nil }
        }
        Self.applyInteractionSchema(interactionsReady, to: &snapshot)
        for index in snapshot.chats.indices where snapshot.chats[index].running {
            if let action = liveActivity[snapshot.chats[index].id] { snapshot.chats[index].activity = action }
        }
        liveMessages = liveMessages.filter { key, _ in snapshot.chats.contains { $0.id == key } }
        liveActivity = liveActivity.filter { key, _ in snapshot.chats.contains { $0.id == key && $0.running } }
        // Before the snapshot check: a long message keeps growing after its clipped snapshot copy stopped changing.
        try await publishWeb(&snapshot, model: model, api: api, generation: generation, targetDevice: targetDevice, unfinished: unfinished,
                             allowWhileStopping: allowWhileStopping)
        guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return .superseded }
        // A chat where only the agent's current action or sub-agent/task progress changed is not written again:
        // phones get frequent progress over the live channel, and the database gets status/lifecycle changes.
        if keepsLocal, let previousPublished {
            for index in snapshot.chats.indices {
                guard let old = previousPublished.chats.first(where: { $0.id == snapshot.chats[index].id }) else { continue }
                var chat = snapshot.chats[index]
                chat.activity = old.activity; chat.lastActivityAt = old.lastActivityAt; chat.progress?.activeTool = old.progress?.activeTool
                if chat.running, old.running {
                    chat.totalMessages = old.totalMessages
                    chat.turnSummaries = old.turnSummaries
                }
                if let current = chat.subagents, let prior = old.subagents,
                   current.count == prior.count,
                   zip(current, prior).allSatisfy({ $0.sameLifecycle(as: $1) }) {
                    chat.subagents = prior
                }
                if let current = chat.backgroundTasks, let prior = old.backgroundTasks,
                   current.count == prior.count,
                   zip(current, prior).allSatisfy({ $0.sameLifecycle(as: $1) }) {
                    chat.backgroundTasks = prior
                }
                if let current = chat.codingWorkers, let prior = old.codingWorkers,
                   current.count == prior.count,
                   zip(current, prior).allSatisfy({ $0.sameLifecycle(as: $1) }) {
                    chat.codingWorkers = prior
                }
                if chat == old { snapshot.chats[index] = old }
            }
        }
        guard snapshot != previousPublished else { return .unchanged }
        let owner = try await api.owner()
        try Task.checkCancellation()
        guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return .superseded }
        let bytes = try await api.publishChanges(RemoteDevice(id: targetDevice, owner: owner, snapshot: snapshot), previous: previousPublished,
                                                 keepsProjects: overviewReady)
        AppLog.remote.info("Snapshot update sent: \(bytes, privacy: .public) bytes, projects \(snapshot.projects == previousPublished?.projects ? "unchanged" : "changed", privacy: .public), mode \(mode.rawValue, privacy: .public)")
        try Task.checkCancellation()
        guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping), device == targetDevice else { return .sent }
        lastPublished = snapshot
        lastPublishedDevice = targetDevice
        return .sent
    }
    nonisolated static func prepareWebMessages(stored: [WebMessageInput], live: [WebMessageInput], limit: Int,
                                               previousSeqs: [String: Int]) async -> (list: [WebMessageInput], messages: [RemoteWebMessage], turnByMessage: [String: String]) {
        await withCheckedContinuation { continuation in
            webWorkQueue.async {
                Perf.recordMainThreadIO("MobileRemoteHost.publishWeb")
                var list = stored
                for item in live {
                    if let i = list.firstIndex(where: { $0.id == item.id }) { list[i] = item }
                    else { list.append(item) }
                }
                list = Array(list.suffix(limit))
                let seqs = WebChats.sequence(list.map(\.id), previous: previousSeqs)
                let messages = zip(list, seqs).map {
                    RemoteWebMessage(id: $0.id, seq: $1, role: $0.role, fullText: $0.text, origin: $0.origin, at: $0.at, duration: $0.duration)
                }
                var lastID: [String: String] = [:]
                for item in stored where item.role == "assistant" {
                    if let turn = item.turnID { lastID[turn] = item.id }
                }
                let turnByMessage = Dictionary(uniqueKeysWithValues: lastID.map { ($0.value, $0.key) })
                continuation.resume(returning: (list, messages, turnByMessage))
            }
        }
    }
    nonisolated private static func hashWebMessages(_ messages: [RemoteWebMessage]) async -> [String: WebMessageDigest] {
        await withCheckedContinuation { continuation in
            webWorkQueue.async {
                let current = Dictionary(messages.map { ($0.id, WebMessageDigest(seq: $0.seq, hash: $0.hashValue)) },
                                         uniquingKeysWith: { first, _ in first })
                continuation.resume(returning: current)
            }
        }
    }
    /// Uploads the full text of the chats the snapshot lists (web chats: the latest `WebChats.messageLimit` messages,
    /// the phone's other chats: `phoneMessageLimit`): only changed messages, in bounded chunks, with the complete ID
    /// list when messages left the chat's window. Chats that left the snapshot leave the cloud.
    private func publishWeb(_ snapshot: inout RemoteSnapshot, model: WorkspaceModel, api: RemoteAPI,
                            generation: UInt64, targetDevice: String, unfinished: [String: String],
                            allowWhileStopping: Bool) async throws {
        guard webReady else { return }
        let slideRevision = await RemoteSlideArchive.shared.revision
        guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
        var shown: Set<String> = []
        for index in snapshot.chats.indices {
            let id = snapshot.chats[index].id
            let limit = snapshot.chats[index].web == true ? WebChats.messageLimit : WebChats.phoneMessageLimit
            guard let chat = model.chat(id),
                  let stored = await model.webMessages(id, limit: limit) else { continue }
            // The cloud drops a chat 15 days after this date; a phone chat idle that long shows its clipped text until
            // the next subscription uploads it again.
            let active = WebChats.lastActive(updated: chat.updated, webSince: chat.webSince) ?? chat.updated
            try Task.checkCancellation()
            guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
            shown.insert(id)
            guard !webRejected.contains(id) else { continue }
            let previous = webPublished[id]
            let previousSeqs = previous?.messages.mapValues(\.seq) ?? [:]
            // An unfinished message the cloud already has keeps its row as it is; a new one gets its row when it ends.
            let writing = unfinished[id], keptRow = writing.flatMap { previous?.messages[$0] }
            let omitted = keptRow == nil ? writing : nil
            let running = model.isChatWorking(id)
            let run = model.runs[id]
            let (_, runningSince) = model.runActivity(threadID: id)
            let resolvedTimestamps = RemoteMessage.resolveTimestamps(
                for: stored,
                running: running,
                runningTurnID: run?.turnID,
                runningSince: runningSince,
                formatDate: WorkspaceModel.remoteTimestampFormatter.string(from:)
            )
            let storedInputs = zip(stored, resolvedTimestamps).compactMap { item, resolved -> WebMessageInput? in
                guard item.id != omitted else { return nil }
                return WebMessageInput(id: item.id, role: item.kind, text: item.text, turnID: item.turnID, origin: item.origin,
                                       at: resolved.at, duration: resolved.duration)
            }
            let liveInputs: [WebMessageInput] = (id != model.chatID ? webLive[id] : nil)?.filter { $0.id != omitted }.map {
                WebMessageInput(id: $0.id, role: $0.role, text: $0.text, turnID: nil, origin: $0.origin, at: $0.at, duration: $0.duration)
            } ?? []
            let projectRecord = model.project(chat.projectID)
            let imageAccess = allowedImageRoots(for: chat, project: projectRecord)
            let cacheKey = WebChatCacheKey(
                limit: limit,
                projectID: chat.projectID,
                nativeSession: chat.nativeSession,
                allowedRootPaths: imageAccess.roots.map(\.path),
                attachmentsEnabled: attachmentsEnabled,
                attachmentsReady: attachmentsReady,
                webImagesReady: webImagesReady,
                videosReady: videosReady,
                previousSeqs: previousSeqs,
                stored: storedInputs,
                live: liveInputs,
                slideRevision: slideRevision
            )
            let messages: [RemoteWebMessage]
            var current: [String: WebMessageDigest]
            if let cached = webPublishCache[id], cached.key == cacheKey {
                messages = cached.messages
                current = cached.current
            } else {
                let prepared = await Self.prepareWebMessages(stored: storedInputs, live: liveInputs, limit: limit, previousSeqs: previousSeqs)
                try Task.checkCancellation()
                guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
                var built = prepared.messages
                let scope = attachmentsEnabled && attachmentsReady ? chat.projectID.uuidString + "/" + id : nil
                for messageIndex in built.indices {
                    let message = built[messageIndex]
                    let previews: RemoteGeneratedImagePreviews.Result
                    if message.role == "user" {
                        previews = await imagePreviews.received(text: prepared.list[messageIndex].text, project: chat.projectID, chat: id,
                                                                originals: attachmentsEnabled,
                                                                allowedRoots: imageAccess.roots, baseDirectory: imageAccess.baseDirectory,
                                                                maxCount: 16, maxPerImageBytes: 160 * 1024, videos: videosReady && scope != nil)
                    } else if message.role == "assistant" {
                        previews = await imagePreviews.previews(text: message.text, session: chat.nativeSession,
                                                              scope: scope, turn: prepared.turnByMessage[message.id],
                                                              allowedRoots: imageAccess.roots, baseDirectory: imageAccess.baseDirectory,
                                                              maxCount: scope == nil ? 4 : 16, maxPerImageBytes: 160 * 1024,
                                                              videos: videosReady && scope != nil)
                    } else { continue }
                    try Task.checkCancellation()
                    guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
                    if webImagesReady {
                        built[messageIndex].images = previews.images.isEmpty ? nil : previews.images
                        built[messageIndex].imageError = previews.failed ? true : nil
                    } else if !previews.images.isEmpty || previews.failed {
                        built[messageIndex].text = RemoteMessage.clip(built[messageIndex].text + "\n\n" + L10n.text(
                            "Для показа изображения в браузере обновите облачную схему Switchboard (web images).",
                            "To show this image in the browser, update the Switchboard cloud schema (web images)."), limit: RemoteWebMessage.textLimit)
                    }
                }
                // shortcut: the table takes only `user` and `assistant` (`remote_web_messages.role`); drop this once a migration adds `refusal`.
                for messageIndex in built.indices where built[messageIndex].role == "refusal" { built[messageIndex].role = "assistant" }
                let digests = await Self.hashWebMessages(built)
                try Task.checkCancellation()
                guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
                messages = built
                current = digests
                webPublishCache[id] = WebChatCacheEntry(key: cacheKey, messages: built, current: digests)
            }
            if let writing, let keptRow, current[writing] != nil { current[writing] = keptRow }
            snapshot.chats[index].webMessages = messages.count
            let changed = messages.filter { previous?.messages[$0.id]?.hash != current[$0.id]?.hash }
            // The first upload of a subscription, or messages that left the window: the cloud keeps only `current`.
            let replace = previous == nil || previous!.messages.keys.contains { current[$0] == nil }
            guard !changed.isEmpty || replace || previous?.active != active else { continue }
            let chunks = changed.isEmpty ? [[]] : WebChats.chunks(changed)
            do {
                for (number, chunk) in chunks.enumerated() {
                    try await api.putWebChat(device: targetDevice, chat: id, active: active, messages: chunk,
                                             keep: replace && number == chunks.count - 1 ? messages.map(\.id) : nil)
                    try Task.checkCancellation()
                    guard canContinuePublish(generation: generation, allowWhileStopping: allowWhileStopping) else { return }
                }
            } catch let failure as RemoteFailure where failure.refusedRows {
                guard generation == publishGeneration else { return }
                AppLog.remote.error("Full text of chat \(id, privacy: .public) refused by the cloud (\(failure.localizedDescription, privacy: .public)); its clipped text stays")
                webRejected.insert(id); snapshot.chats[index].webMessages = nil
                continue
            }
            guard generation == publishGeneration else { return }
            AppLog.remote.info("Full text sent: chat \(id, privacy: .public), \(changed.count, privacy: .public) messages, \(changed.reduce(0) { $0 + $1.text.utf8.count }, privacy: .public) bytes")
            webPublished[id] = (current, active)
            if var entry = webPublishCache[id] {
                entry.key.previousSeqs = current.mapValues(\.seq)
                webPublishCache[id] = entry
            }
        }
        guard generation == publishGeneration else { return }
        model.keepWebHistory(shown)
        webLive = webLive.filter { shown.contains($0.key) }
        webPublishCache = webPublishCache.filter { shown.contains($0.key) }
        for id in Set(webPublished.keys).union(webCloud).subtracting(shown) {
            try await api.dropWebChat(device: targetDevice, chat: id)
            guard generation == publishGeneration else { return }
            webPublished[id] = nil; webCloud.remove(id)
        }
    }
    /// Without the interactions schema the cloud queue cannot carry answers, queued or interrupt-and-send messages:
    /// those phone actions are withdrawn, while the requests and the queue stay visible.
    static func applyInteractionSchema(_ ready: Bool, to snapshot: inout RemoteSnapshot) {
        guard !ready else { return }
        for index in snapshot.chats.indices {
            snapshot.chats[index].canQueue = nil; snapshot.chats[index].canInterrupt = nil
            if var interactions = snapshot.chats[index].interactions {
                for item in interactions.indices { interactions[item].requireMac(.setup) }
                snapshot.chats[index].interactions = interactions
            }
        }
    }
    /// Model changes arrive at delta rate while a chat streams; the phone receives at most one snapshot per second.
    static let publicationInterval: Duration = .seconds(1)
    /// How long the one-second cadence stays on after the phone was last seen or last sent a command.
    static let activeWindow: TimeInterval = 60 * 60
    static let quietIntervalChoices = [10, 30, 60]
    static let defaultQuietIntervalMinutes = 30
    /// A phone in the channel, or one seen within the active window, keeps the one-second cadence.
    func phoneActive(now: Date? = nil) -> Bool {
        phonePresent || phoneActiveUntil.map { (now ?? self.now()) < $0 } == true
    }
    /// Delay of a publication. Without an active phone (and with quiet publishing on) it is the quiet interval, even
    /// for an `immediate` request: nobody reads the cloud copy, which still receives every change, just later.
    /// Otherwise an immediate request does not wait and the others coalesce for one second.
    func publicationDelay(immediate: Bool = false, now: Date? = nil) -> Duration {
        if quietPublishing, !phoneActive(now: now) { return .seconds(60 * quietIntervalMinutes) }
        return immediate ? .zero : Self.publicationInterval
    }
    /// What is left of the quiet interval for the change that waits longest.
    func remainingQuietDelay(now: Date? = nil) -> Duration {
        let interval = Duration.seconds(60 * quietIntervalMinutes)
        guard let since = pendingPublicationSince else { return interval }
        return max(.zero, interval - .seconds((now ?? self.now()).timeIntervalSince(since)))
    }
    func notePhonePresence(_ present: Bool, now: Date? = nil) {
        if phonePresent || present { notePhoneActivity(now: now) }
        phonePresent = present
    }
    func notePhoneActivity(now: Date? = nil) {
        phoneActiveUntil = (now ?? self.now()).addingTimeInterval(Self.activeWindow)
    }
    /// `immediate` skips the one-second coalescing while a phone is active: a phone that just appeared, or the outcome
    /// of a command it sent. It also cuts short a quiet-interval wait that began before the phone appeared.
    func requestPublication(immediate: Bool = false) {
        guard enabled, !sleeping, !stopping else { return }
        if connectionState == .syncing { dirtyWhileSyncing = true }
        guard connectionState == .connected else { return }
        enqueuePublication(delay: publicationDelay(immediate: immediate))
    }
    private func enqueuePublication(delay: Duration) {
        pendingPublicationSince = pendingPublicationSince ?? now()
        publication.enqueue(delay: delay, operation: { [weak self] in
            guard let self else { return }
            pendingPublicationSince = nil
            // Decided at the run: a phone can appear while a quiet publication waits.
            _ = try await publish(mode: !quietPublishing || phoneActive() ? .active : .quiet)
        }, failure: { [weak self] error in self?.realtime?.recover(from: error) })
    }
    private func publish(mode: PublishMode, allowWhileStopping: Bool = false) async throws -> PublishOutcome {
        guard let publishOverride else { return try await publishCurrent(mode: mode, allowWhileStopping: allowWhileStopping) }
        try await publishOverride(mode)
        return .sent
    }
    private func cancelPublication() {
        publication.cancel(); pendingPublicationSince = nil
    }
    func observe(_ event: AgentEvent, thread: String?) {
        guard enabled, let thread, let model,
              let chat = model.chat(thread), projects.contains(chat.projectID.uuidString) else { return }
        let continuesReply = observeReply(event, thread: thread)
        if webReady { observeWeb(event, thread: thread) }
        switch event.payload {
        case .item(let item) where item.kind == "activity":
            // Same one-line headline as the desktop working row.
            liveActivity[thread] = String(TranscriptScrollView.activityHeadline(item.text).prefix(RemoteChat.activityLimit))
        case .started:
            liveActivity[thread] = nil
        case .item(let item) where RemoteTurnHistory.isMessage(item):
            if item.kind != "user" { liveActivity[thread] = nil }
            let timestamp = WorkspaceModel.remoteTimestampFormatter.string(from: item.timing?.completedAt ?? item.createdAt ?? Date())
            let message = RemoteMessage(id: item.id, role: item.kind, fullText: item.text, origin: item.origin,
                                        at: timestamp, duration: item.timing?.resolvedDurationSeconds)
            var entries = liveMessages[thread] ?? []
            if let i = entries.firstIndex(where: { $0.id == item.id }) { entries[i] = message } else { entries.append(message) }
            liveMessages[thread] = Array(entries.suffix(20))
        case .delta(_, let id, let text):
            var entries = liveMessages[thread] ?? []
            liveActivity[thread] = nil
            if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].append(text) }
            else {
                var message = lastPublished?.chats.first(where: { $0.id == thread })?.messages.first(where: { $0.id == id })
                    ?? RemoteMessage(id: id, role: "assistant", text: "", at: WorkspaceModel.remoteTimestampFormatter.string(from: Date()))
                message.append(text)
                entries.append(message)
            }
            liveMessages[thread] = Array(entries.suffix(20))
        default: break
        }
        requestLive(thread)
        // The rest of this message changes nothing in the cloud until it ends.
        if continuesReply, keepsLiveTextLocal { return }
        requestPublication()
    }
    // MARK: Live text
    /// Coalescing of streamed text for the phones; a long message is drawn again as a whole, so it comes less often.
    static let liveInterval: Duration = .milliseconds(300), longLiveInterval: Duration = .seconds(1)
    static let longLiveText = 20_000
    /// Every phone takes live packets, or none is present: unfinished messages and the current action stay out of the cloud.
    /// Otherwise the cloud gets them with every publication, as an older web client expects.
    var keepsLiveTextLocal: Bool {
        guard webReady else { return false }
        guard let presence = realtime?.presence, !presence.phones.isEmpty else { return true }
        return realtime?.canSendPackets == true && presence.livePhones == presence.phones
    }
    /// True while the open transcript changes only by text added to the reply that phones get live.
    var transcriptOnlyExtendsLiveReply: Bool {
        guard let chat = model?.chatID, let reply = replies[chat], model?.transcript.activeDeltaIDs == [reply.message] else { return false }
        return keepsLiveTextLocal
    }
    private func isWatched(_ chat: String) -> Bool {
        guard let live = realtime?.presence.livePhones else { return false }
        return phoneChats.contains { $0.value == chat && live.contains($0.key) }
    }
    private func nextRun() -> Int { liveRun += 1; return liveRun }
    /// Follows the message the agent writes; true when `event` only adds text to it. Runs before `observeWeb`, whose
    /// entry still has the streamed text when the final one arrives.
    private func observeReply(_ event: AgentEvent, thread: String) -> Bool {
        guard webReady else { return false }
        func streamed(_ id: String) -> String { webLive[thread]?.last { $0.id == id }?.text ?? "" }
        switch event.payload {
        case .delta(_, let id, let text):
            if replies[thread]?.message == id { replies[thread]!.append(text); return true }
            endReply(thread, text: nil)
            replies[thread] = RemoteLiveReply(message: id, run: nextRun(), text: streamed(id) + text)
        case .item(let item):
            guard let reply = replies[thread] else { return false }
            // Compared as bytes: equal strings can differ in Unicode normalization.
            endReply(thread, text: item.id == reply.message && !item.text.utf8.elementsEqual(streamed(item.id).utf8) ? item.text : nil)
        case .started, .completed: endReply(thread, text: nil)
        default: break
        }
        return false
    }
    /// `text` is the message's final text when it differs from the streamed one.
    private func endReply(_ thread: String, text: String?) {
        guard var reply = replies.removeValue(forKey: thread), isWatched(thread) else { return }
        if let text { reply.restart(run: nextRun(), text: text) }
        endedReplies[thread, default: []] += reply.packets(finished: true)
        AppLog.remote.info("Live message ended: chat \(thread, privacy: .public)")
    }
    /// A phone shows another chat, missed a packet, or asks for a sub-agent's, task's or queued message's details on demand.
    private func receiveLive(_ packet: [String: String]) {
        guard enabled, !sleeping else { return }
        if packet["kind"] == "work_detail" {
            receiveWorkDetailRequest(packet)
            return
        }
        if packet["kind"] == "queue_detail" {
            receiveQueueDetailRequest(packet)
            return
        }
        if packet["kind"].map(Self.chatDetailKinds.contains) == true {
            receiveChatDetailRequest(packet)
            return
        }
        if packet["kind"] == "skills_list" {
            receiveSkillsListRequest(packet)
            return
        }
        if packet["kind"] == "archive_list" || packet["kind"] == "archive_chat" {
            receiveArchiveRequest(packet)
            return
        }
        if packet["kind"] == "backlog_cards" {
            receiveBacklogCardsRequest(packet)
            return
        }
        if packet["kind"] == "chat_history" || packet["kind"] == "turn_detail" {
            receiveHistoryRequest(packet)
            return
        }
        if packet["kind"] == "project_chats" || packet["kind"] == "routine_detail" {
            receiveProjectRequest(packet)
            return
        }
        if packet["kind"] == "backlog_detail" || packet["kind"] == "overview_card_body" {
            receiveOverviewDetailRequest(packet)
            return
        }
        guard packet["kind"] == "watch", let phone = packet["phone"], UUID(uuidString: phone) != nil else { return }
        guard packet["device"]?.lowercased() == device.lowercased(), let chat = packet["chat"],
              let record = model?.chat(chat), record.takesMessages, projects.contains(record.projectID.uuidString) else { phoneChats[phone] = nil; return }
        if phoneChats.count >= 50, let present = realtime?.presence.phones { phoneChats = phoneChats.filter { present.contains($0.key) } }
        phoneChats[phone] = chat
        AppLog.remote.info("Phone shows chat \(chat, privacy: .public), live text \(self.keepsLiveTextLocal ? "only" : "and cloud", privacy: .public)")
        restartLive(chat)
    }
    private func receiveWorkDetailRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true,
              packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let chat = packet["chat"],
              let req = packet["req"], !req.isEmpty, req.count <= 64,
              let target = packet["target"], ["subagent", "task", "coding_worker"].contains(target),
              let id = packet["id"], !id.isEmpty, id.count <= 200,
              let model, let record = model.chat(chat), record.takesMessages,
              projects.contains(record.projectID.uuidString) else { return }
        let targetDevice = device
        Task { [weak self] in
            guard let self, self.enabled, !self.sleeping, let model = self.model, let realtime = self.realtime, realtime.canSendPackets else { return }
            let detail: RemoteWorkDetail
            if target == "coding_worker" {
                detail = model.remoteCodingWorkerDetail(chat: chat, id: id)
            } else if target == "subagent" {
                if let agent = model.subagents[chat]?.first(where: { $0.id == id }) {
                    detail = RemoteWorkDetail.forSubagent(agent)
                } else {
                    detail = RemoteWorkDetail(notFound: true)
                }
            } else {
                if let task = model.backgroundTasks[chat]?.first(where: { $0.id == id }) {
                    var output: AgentTaskOutput?
                    var outputError: String?
                    if task.hasOutput {
                        do {
                            output = try await model.taskOutput(threadID: chat, task: id)
                        } catch {
                            outputError = task.status == .running
                                ? error.localizedDescription
                                : L10n.text("Вывод больше недоступен: процесс завершён.", "The output is no longer available: the process has ended.")
                        }
                    }
                    detail = RemoteWorkDetail.forBackgroundTask(task, output: output, outputError: outputError)
                } else {
                    detail = RemoteWorkDetail(notFound: true)
                }
            }
            guard self.enabled, !self.sleeping, let realtime = self.realtime, realtime.canSendPackets else { return }
            let reply: [String: String] = [
                "kind": "work_detail",
                "device": targetDevice,
                "chat": chat,
                "phone": phone,
                "req": req,
                "target": target,
                "id": id,
                "data": detail.encodedJSON(),
            ]
            try? await realtime.sendLive(reply)
        }
    }
    /// Sends one queued message's full text to the web client that wants to edit it; the snapshot has only its start.
    private func receiveQueueDetailRequest(_ packet: [String: String]) {
        guard let realtime, realtime.canSendPackets,
              packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let chat = packet["chat"],
              let req = packet["req"], !req.isEmpty, req.count <= 64,
              let id = packet["id"], !id.isEmpty, id.count <= 200,
              let model, let record = model.chat(chat), record.takesMessages,
              projects.contains(record.projectID.uuidString) else { return }
        let detail = RemoteQueuedMessageDetail(id: id, text: model.queue(for: chat).first { $0.id == id }?.text)
        let reply: [String: String] = [
            "kind": "queue_detail",
            "device": device,
            "chat": chat,
            "phone": phone,
            "req": req,
            "id": id,
            "data": detail.encodedJSON(),
        ]
        Task { try? await realtime.sendLive(reply) }
    }
    /// Sends a page of a long approval, a large form or the chat's queue to the web client that shows it. None is stored in the cloud.
    private func receiveChatDetailRequest(_ packet: [String: String]) {
        guard let realtime, realtime.canSendPackets, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64, let kind = packet["kind"],
              let model, let answer = Self.chatDetailAnswer(packet, model: model, projects: projects) else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req].merging(answer) { own, _ in own }
        Task { try? await realtime.sendLive(reply) }
    }
    static let chatDetailKinds: Set<String> = ["approval_detail", "interaction_detail", "queue_list"]
    /// The request's own fields and `data`; nil for an invalid request and for a chat that is not shared.
    static func chatDetailAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) -> [String: String]? {
        guard let chat = packet["chat"], let record = model.chat(chat), record.takesMessages, projects.contains(record.projectID.uuidString),
              let offset = Int(packet["offset"] ?? "0"), offset >= 0 else { return nil }
        func pending(_ id: String) -> AgentInteraction? { model.pending.first { $0.threadID == chat && $0.interaction.id == UUID(uuidString: id) }?.interaction }
        var answer = ["chat": chat, "offset": String(offset)]
        switch packet["kind"] {
        case "approval_detail":
            guard let id = packet["approval"], UUID(uuidString: id) != nil else { return nil }
            var details: String?
            if let interaction = pending(id), case .approval = interaction.kind { details = interaction.details }
            answer["approval"] = id
            answer["data"] = RemoteApprovalDetail.encodedJSON(chat: chat, approval: id, details: details, offset: offset)
        case "interaction_detail":
            guard let id = packet["interaction"], UUID(uuidString: id) != nil else { return nil }
            answer["interaction"] = id
            answer["data"] = RemoteInteractionDetail.encodedJSON(chat: chat, interaction: id, form: pending(id).flatMap(RemoteInteraction.fullJSON), offset: offset)
        case "queue_list": answer["data"] = model.remoteQueueList(chat: chat, offset: offset).encodedJSON()
        default: return nil
        }
        return answer["data"] == nil ? nil : answer
    }
    /// Sends the skills a chat of this project can use; the web composer asks when the user types `/`.
    private func receiveSkillsListRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true,
              packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64,
              let requested = packet["project"], let projectID = UUID(uuidString: requested), projects.contains(projectID.uuidString),
              let model, let project = model.state.projects.first(where: { $0.id == projectID }) else { return }
        let agent = packet["agent"].flatMap { tag in model.agentIDs.first { model.profile($0)?.remoteAgent == tag } }
        let syntax = agent.flatMap { SkillSuggestions.syntax(for: $0.agent) } ?? .slash
        var reply = ["kind": "skills_list", "device": device, "project": requested, "phone": phone, "req": req]
        if let agent { reply["agent"] = model.profile(agent)?.remoteAgent }
        let path = project.path
        Task { [weak self, reply] in
            let data = await Task.detached(priority: .utility) {
                RemoteSkillsList(SkillSuggestions.skills(syntax, projectPath: path), syntax: syntax).encodedJSON()
            }.value
            guard let self, self.enabled, !self.sleeping, self.projects.contains(projectID.uuidString),
                  let realtime = self.realtime, realtime.canSendPackets else { return }
            try? await realtime.sendLive(reply.merging(["data": data]) { $1 })
        }
    }
    /// Sends a page of the archive, or of one archived chat, to the web client that shows it. Neither is stored in the cloud.
    private func receiveArchiveRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64, let kind = packet["kind"] else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req]
        Task { [weak self] in
            guard let self, let model = self.model,
                  let answer = await Self.archiveAnswer(packet, phone: phone, model: model, projects: self.projects),
                  self.enabled, !self.sleeping, let realtime = self.realtime, realtime.canSendPackets else { return }
            try? await realtime.sendLive(reply.merging(answer) { own, _ in own })
        }
    }
    /// The request's own fields and `data`; nil for an invalid request and for a search that a newer one of this phone replaced.
    static func archiveAnswer(_ packet: [String: String], phone: String, model: WorkspaceModel, projects: Set<String>) async -> [String: String]? {
        if packet["kind"] == "archive_chat" {
            guard let chat = packet["chat"], !chat.isEmpty, chat.count <= 200, (packet["before"]?.count ?? 0) <= 500 else { return nil }
            let before = packet["before"].flatMap { $0.isEmpty ? nil : $0 }
            return ["chat": chat, "data": await model.remoteArchiveChatDetail(chat, projects: projects, before: before).encodedJSON()]
        }
        var project: String?
        if let requested = packet["project"], !requested.isEmpty {
            guard let id = UUID(uuidString: requested)?.uuidString, projects.contains(id) else { return nil }
            project = id
        }
        guard let list = try? await model.remoteArchiveList(projects: projects, project: project, query: packet["query"] ?? "",
                                                            offset: packet["offset"].flatMap(Int.init) ?? 0,
                                                            scope: "remote-archive-" + phone.lowercased()) else { return nil }
        return ["project": packet["project"] ?? "", "data": list.encodedJSON()]
    }
    /// Sends a page of backlog cards to the web client that shows them. It is not stored in the cloud.
    private func receiveBacklogCardsRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64,
              let model, let answer = Self.backlogCardsAnswer(packet, model: model, projects: projects) else { return }
        let reply = ["kind": "backlog_cards", "device": device, "phone": phone, "req": req].merging(answer) { own, _ in own }
        Task { [weak self] in
            guard let self, self.enabled, !self.sleeping, let realtime = self.realtime, realtime.canSendPackets else { return }
            try? await realtime.sendLive(reply)
        }
    }
    /// The request's `project` and `data`; nil for a project that is not shared and for an unknown filter.
    static func backlogCardsAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) -> [String: String]? {
        func value(_ key: String) -> String? { packet[key].flatMap { $0.isEmpty ? nil : $0 } }
        /// Absent means the default; a value that this version does not know refuses the request.
        func choice<Choice: RawRepresentable>(_ key: String, _ standard: Choice) -> Choice? where Choice.RawValue == String {
            value(key).map(Choice.init(rawValue:)) ?? standard
        }
        var filter = BacklogCardsFilter()
        if let requested = value("project") {
            guard let id = UUID(uuidString: requested), projects.contains(id.uuidString) else { return nil }
            filter.projectID = id
        }
        guard let status = choice("status", filter.status), let zone = choice("zone", filter.zone), let effort = choice("effort", filter.effort),
              let origin = choice("origin", filter.origin), let sort = choice("sort", filter.sort) else { return nil }
        filter.status = status; filter.zone = zone; filter.effort = effort; filter.origin = origin; filter.sort = sort
        filter.query = String((packet["query"] ?? "").prefix(RemoteBacklogCardsPage.queryLimit))
        let page = model.remoteBacklogCardsPage(filter, projects: projects, offset: packet["offset"].flatMap(Int.init) ?? 0)
        return ["project": packet["project"] ?? "", "data": page.encodedJSON()]
    }
    /// Sends older messages of a chat, or what the agent did in one turn, to the web client that shows the chat. Neither is stored in the cloud.
    private func receiveHistoryRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64, let kind = packet["kind"] else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req]
        Task { [weak self] in
            guard let self, let model = self.model else { return }
            let answer = kind == "chat_history" ? await Self.chatHistoryAnswer(packet, model: model, projects: self.projects)
                : await Self.turnDetailAnswer(packet, model: model, projects: self.projects)
            // The project may have left the shared ones while the page was built.
            guard let answer, self.enabled, !self.sleeping, let realtime = self.realtime, realtime.canSendPackets,
                  answer["chat"].flatMap(model.chat).map({ self.projects.contains($0.projectID.uuidString) }) != false else { return }
            try? await realtime.sendLive(reply.merging(answer) { own, _ in own })
        }
    }
    /// The request's chat and `data`; nil for an invalid request.
    static func chatHistoryAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) async -> [String: String]? {
        guard let chat = packet["chat"], !chat.isEmpty, chat.count <= 200, (packet["before"]?.count ?? 0) <= 500 else { return nil }
        let before = packet["before"].flatMap { $0.isEmpty ? nil : $0 }
        return ["chat": chat, "data": await model.remoteChatHistory(chat, projects: projects, before: before).encodedJSON()]
    }
    /// The request's own fields and `data`; nil for an invalid request.
    static func turnDetailAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) async -> [String: String]? {
        guard let chat = packet["chat"], !chat.isEmpty, chat.count <= 200,
              let turn = packet["turn"], !turn.isEmpty, turn.count <= 500,
              let section = packet["section"].flatMap(RemoteTurnDetail.Section.init(rawValue:)),
              let offset = Int(packet["offset"] ?? "0"), offset >= 0 else { return nil }
        let step = packet["step"].flatMap { $0.isEmpty ? nil : $0 }
        guard (step?.count ?? 0) <= 500, section != .step || step != nil else { return nil }
        let detail = await model.remoteTurnDetail(chat, projects: projects, turn: turn, section: section.rawValue, step: step, offset: offset)
        var answer = ["chat": chat, "turn": turn, "section": section.rawValue, "offset": String(offset), "data": detail.encodedJSON()]
        answer["step"] = step
        return answer
    }
    /// Sends a page of one project's active chats, or one of its routines, to the web client that shows them. Neither is stored in the cloud.
    private func receiveProjectRequest(_ packet: [String: String]) {
        guard let realtime, realtime.canSendPackets, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64, let kind = packet["kind"], let model,
              let answer = kind == "routine_detail" ? Self.routineDetailAnswer(packet, model: model, projects: projects)
                : Self.projectChatsAnswer(packet, model: model, projects: projects) else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req].merging(answer) { own, _ in own }
        Task { try? await realtime.sendLive(reply) }
    }
    /// The request's project and `data`; nil for an invalid request.
    static func projectChatsAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) -> [String: String]? {
        guard let requested = packet["project"], let project = UUID(uuidString: requested), projects.contains(project.uuidString),
              let offset = Int(packet["offset"] ?? "0"), offset >= 0 else { return nil }
        return ["project": requested, "data": model.remoteProjectChats(projectID: project, offset: offset, projects: projects).encodedJSON()]
    }
    /// The request's own fields and `data`; nil for an invalid request and for a project that is not shared.
    static func routineDetailAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) -> [String: String]? {
        guard let requested = packet["project"], let project = UUID(uuidString: requested), projects.contains(project.uuidString),
              model.project(project)?.isRemoved == false,
              let requestedJob = packet["job"], let job = UUID(uuidString: requestedJob) else { return nil }
        return ["project": requested, "job": requestedJob,
                "data": model.remoteRoutineDetail(project: project, job: job, projects: projects).encodedJSON()]
    }
    /// Sends the source of a backlog decision, or the body of a project card that did not fit into the snapshot. Neither is stored in the cloud.
    private func receiveOverviewDetailRequest(_ packet: [String: String]) {
        guard realtime?.canSendPackets == true, packet["device"]?.lowercased() == device.lowercased(),
              let phone = packet["phone"], UUID(uuidString: phone) != nil,
              let req = packet["req"], !req.isEmpty, req.count <= 64, let kind = packet["kind"] else { return }
        let reply = ["kind": kind, "device": device, "phone": phone, "req": req]
        Task { [weak self] in
            guard let self, let model = self.model,
                  let answer = await Self.overviewDetailAnswer(packet, model: model, projects: self.projects),
                  self.enabled, !self.sleeping, let realtime = self.realtime, realtime.canSendPackets else { return }
            try? await realtime.sendLive(reply.merging(answer) { own, _ in own })
        }
    }
    /// The request's own fields and `data`; nil for an invalid request and for a project that is not shared.
    static func overviewDetailAnswer(_ packet: [String: String], model: WorkspaceModel, projects: Set<String>) async -> [String: String]? {
        guard let requested = packet["project"], let id = UUID(uuidString: requested), projects.contains(id.uuidString),
              model.project(id)?.isRemoved == false else { return nil }
        if packet["kind"] == "backlog_detail" {
            guard let item = packet["item"], !item.isEmpty, item.count <= 500 else { return nil }
            return ["project": requested, "item": item, "data": model.remoteBacklogDetail(project: id, item: item).encodedJSON()]
        }
        guard let card = packet["card"], !card.isEmpty, card.count <= 500, let digest = packet["digest"], !digest.isEmpty, digest.count <= 200 else { return nil }
        await model.projectOverviews.reread()
        guard model.overviewModuleProjects.contains(where: { $0.id == id }) else { return nil }
        let body = model.projectOverviews.snapshots[id]?.cards.first { $0.id == card && $0.digest == digest }?.body
        return ["project": requested, "card": card, "digest": digest,
                "data": RemoteOverviewCardBody(project: id.uuidString, card: card, digest: digest, body: body).encodedJSON()]
    }
    private func restartLive(_ chat: String) {
        // The packets also answer the phone's request, so it knows that the channel works.
        sentActivity[chat] = nil
        sentWork[chat] = nil
        if let reply = replies[chat], let text = webLive[chat]?.last(where: { $0.id == reply.message })?.text {
            replies[chat]?.restart(run: nextRun(), text: text)
        }
        requestLive(chat, delay: .zero)
    }
    private func liveWorkPayload(for chat: String, model: WorkspaceModel, now: Date = Date()) -> String {
        let format = WorkspaceModel.remoteTimestampFormatter.string(from:)
        let subagents = RemoteSubagent.compact(model.subagents[chat] ?? [], stalled: model.stalledSubagents[chat] ?? [], now: now, formatDate: format)
        let tasks = RemoteBackgroundTask.compact(model.backgroundTasks[chat] ?? [], stalled: model.activity.stalledBackgroundTasks[chat] ?? [], now: now, formatDate: format)
        let work = RemoteLiveWork(subagents: subagents, backgroundTasks: tasks,
                                  codingWorkers: RemoteCodingWorker.compact(model.codingWorkersForDisplay(chatID: chat), formatDate: format))
        return work.isEmpty ? "" : (work.encodedJSON() ?? "")
    }
    private func requestLiveForWatchedWork() {
        guard enabled, !sleeping, realtime?.canSendPackets == true, let model else { return }
        let watched = Set(phoneChats.values).filter { isWatched($0) }
        guard !watched.isEmpty else { return }
        let now = Date()
        for chat in watched {
            let next = liveWorkPayload(for: chat, model: model, now: now)
            let previous = sentWork[chat]
            if (previous == nil && !next.isEmpty) || (previous != nil && previous != next) {
                requestLive(chat)
                return
            }
        }
    }
    private func requestLive(_ chat: String, delay: Duration? = nil) {
        guard enabled, !sleeping, !stopping, realtime?.canSendPackets == true, isWatched(chat) else { return }
        let long = (webLive[chat]?.last?.text.utf8.count ?? 0) > Self.longLiveText
        liveWork.enqueue(delay: delay ?? (long ? Self.longLiveInterval : Self.liveInterval), operation: { [weak self] in
            try await self?.sendLive()
        }, failure: { error in
            // Nothing is lost for good: the phone sees the gap and asks again, and the cloud gets every finished message.
            AppLog.remote.error("Live text not sent: \(error.localizedDescription, privacy: .public)")
        })
    }
    func sendLive() async throws {
        guard let realtime, let model else { return }
        var packets: [[String: String]] = []
        let now = Date()
        for chat in Set(phoneChats.values) where isWatched(chat) {
            var own = endedReplies[chat] ?? []
            own += replies[chat]?.packets() ?? []
            var activity = ["kind": "activity", "turn": "", "text": "", "tool": "", "at": "", "stalledSince": "", "canRetryStuckTurn": ""]
            if let run = model.runs[chat], run.running, let turn = run.turnID {
                activity["turn"] = turn
                activity["text"] = String((liveActivity[chat] ?? model.activity.statuses[chat] ?? "").prefix(RemoteChat.activityLimit))
                activity["tool"] = model.activity.turnProgress[chat].flatMap { $0.turnID == turn ? $0.activeToolTitle : nil }.map { String($0.prefix(140)) }
                let lastAt = model.turnStallClock.turns[chat]?.lastEventAt ?? model.runActivity(threadID: chat).since
                activity["at"] = lastAt.map { WorkspaceModel.remoteTimestampFormatter.string(from: $0) } ?? ""
                activity["canRetryStuckTurn"] = model.canRetryStuckTurn(chat) ? "1" : ""
                activity["stalledSince"] = model.activity.turnStalls[chat].map { WorkspaceModel.remoteTimestampFormatter.string(from: $0.since) } ?? ""
            }
            if sentActivity[chat] != activity { sentActivity[chat] = activity; own.append(activity) }
            let workJSON = liveWorkPayload(for: chat, model: model, now: now)
            if (sentWork[chat] == nil && !workJSON.isEmpty) || (sentWork[chat] != nil && sentWork[chat] != workJSON) {
                sentWork[chat] = workJSON
                own.append(["kind": "work", "data": workJSON])
            }
            packets += own.map { $0.merging(["device": device, "chat": chat]) { own, _ in own } }
        }
        endedReplies = [:]
        for packet in packets { try await realtime.sendLive(packet) }
    }
    /// Full streamed text of a published chat's messages; the stored transcript replaces it once the chat saves.
    private func observeWeb(_ event: AgentEvent, thread: String) {
        var entries = webLive[thread] ?? []
        switch event.payload {
        case .item(let item) where RemoteTurnHistory.isMessage(item):
            let timestamp = WorkspaceModel.remoteTimestampFormatter.string(from: item.timing?.completedAt ?? item.createdAt ?? Date())
            let duration = item.timing?.resolvedDurationSeconds
            if let i = entries.firstIndex(where: { $0.id == item.id }) {
                entries[i].text = item.text
                entries[i].origin = item.origin ?? entries[i].origin
                entries[i].at = item.timing != nil ? timestamp : (entries[i].at ?? timestamp)
                entries[i].duration = duration ?? entries[i].duration
            } else {
                entries.append((item.id, item.kind, item.text, item.origin, timestamp, duration))
            }
        case .delta(_, let id, let text):
            if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].text += text }
            else {
                let timestamp = WorkspaceModel.remoteTimestampFormatter.string(from: Date())
                entries.append((id, "assistant", text, nil, timestamp, nil))
            }
        default: return
        }
        webLive[thread] = Array(entries.suffix(20))
    }
    private func requestCommands() {
        guard enabled, !sleeping, !stopping, connectionState == .connected else { return }
        commandWork.enqueue(operation: { [weak self] in
            guard let self, let api, let model else { return }
            while enabled, !sleeping {
                try Task.checkCancellation()
                let commands = try await api.claim(device: device)
                guard !commands.isEmpty else { return }
                // The commands come from an open cloud client, which waits for the changes they make.
                notePhoneActivity()
                for command in commands {
                    // Once claimed, an uncertain command is never requeued or redispatched.
                    try Task.checkCancellation()
                    var result = "rejected"
                    do {
                        guard projects.contains(command.project), command.device.lowercased() == device.lowercased(),
                              command.owner == (try await api.owner()),
                              interactionsReady || !RemoteCommand.interactionKinds.contains(command.kind),
                              webReady || !(RemoteCommand.webKinds.contains(command.kind) || command.createsWebChat),
                              overviewReady || command.kind != RemoteCommand.controlKind else { throw RemoteFailure.invalidCommand }
                        try await journal.begin(command)
                        let message: RemoteCommand
                        do { message = try RemoteAttachmentInbox.materializePastedTexts(command) }
                        catch { throw RemoteFailure.invalidCommand }
                        if command.attachment_ids != nil {
                            guard attachmentsEnabled, attachmentsReady,
                                  command.createsChat || model.state.chats.contains(where: {
                                      $0.id == command.chat && $0.projectID.uuidString == command.project
                                          && ($0.takesMessages || command.kind == "send" && model.canRemoteSendToArchivedChat($0))
                                  }) else { throw RemoteFailure.invalidCommand }
                            let local: RemoteCommand
                            do { local = try await RemoteAttachmentInbox.receive(message, api: api) }
                            catch { throw RemoteFailure.invalidCommand }
                            if let project = UUID(uuidString: command.project) {
                                _ = await imagePreviews.received(text: local.text, project: project, chat: command.chat, originals: true)
                            }
                            result = try await model.executeRemote(local)
                        } else if command.kind == "file" { result = try await answerFile(command, model: model, api: api) }
                        else if command.kind == "restart" {
                            // The same path as the menu's "Restart after tasks finish": it waits until every chat is idle.
                            guard let requestRestart else { throw RemoteFailure.invalidCommand }
                            requestRestart(); result = "submitted"
                        }
                        else { result = try await model.executeRemote(message) }
                    } catch RemoteFailure.invalidCommand { result = "rejected" }
                    catch {
                        AppLog.remote.error("Remote command \(command.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                        result = "uncertain"
                    }
                    AppLog.remote.notice("Remote command \(command.id, privacy: .public) (\(command.kind, privacy: .public)): \(result, privacy: .public)")
                    try await api.finish(id: command.id, status: result)
                    notePhoneActivity()
                    requestPublication(immediate: true)
                }
            }
        }, failure: { [weak self] error in
            AppLog.remote.error("Remote command intake failed: \(error.localizedDescription, privacy: .public)")
            self?.realtime?.recover(from: error)
        })
    }
    /// Directories a chat is allowed to serve local inline images from: its working directory (or worktree),
    /// the project root, explicitly granted extra roots, and Switchboard's dropped-files directory.
    private func allowedImageRoots(for chat: Chat, project: Project?) -> (roots: [URL], baseDirectory: URL?) {
        let baseDirectory = project.map { URL(fileURLWithPath: chat.workingDirectory(in: $0), isDirectory: true) }
        var roots: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL?) {
            guard let url else { return }
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted { roots.append(url) }
        }
        add(baseDirectory)
        if let project {
            add(URL(fileURLWithPath: project.path, isDirectory: true))
            for extra in project.extraRoots ?? [] {
                add(URL(fileURLWithPath: extra.path, isDirectory: true))
            }
        }
        add(DroppedFiles.directory)
        return (roots, baseDirectory)
    }

    /// Publishes an archived image or video original of this chat for Switchboard Web (`original:<id>`); the agent is not involved.
    private func answerFile(_ command: RemoteCommand, model: WorkspaceModel, api: RemoteAPI) async throws -> String {
        guard let project = UUID(uuidString: command.project).flatMap({ model.project($0) }),
              let chat = model.chat(command.chat), chat.projectID == project.id else { throw RemoteFailure.invalidCommand }
        let path = command.text
        guard path.hasPrefix("original:"), attachmentsEnabled, attachmentsReady,
              let file = await RemoteSlideArchive.shared.original(scope: project.id.uuidString + "/" + chat.id, id: String(path.dropFirst(9))) else {
            throw RemoteFailure.invalidCommand
        }
        try await api.publishOriginal(file, command: command)
        return "submitted"
    }
    /// User-initiated off: unlike quitting, it also stops access from returning on the next launch.
    func turnOff(flushPending: Bool = true) async {
        active = false; clearProblem(); saveConfig()
        await disable(flushPending: flushPending)
    }
    /// `flushPending` sends a change that still waits for its interval; an app restart publishes it by itself.
    func disable(flushPending: Bool = true) async {
        // Another stop in progress owns `transitioning` and ends it; its flush gives way to this stop.
        let wasTransitioning = transitioning && !stopping
        stopping = true
        defer { stopping = false }
        hostLoad.stop()
        flushTask?.cancel()
        let shouldFlush = flushPending && enabled && !sleeping && connectionState == .connected
            && publication.hasPendingWork && model?.restartRequested != true
        cancelPublication(); commandWork.cancel(); liveWork.cancel()
        cancelRestoreRetry()
        pushSetup?.cancel(); pushSetup = nil; push.reset()
        // The state is cleared after the flush and the notice, so `enable` is refused until then.
        if shouldFlush {
            transitioning = true
            await flushPendingPublicationBeforeStop()
            transitioning = wasTransitioning
        }
        enabled = false; sleeping = false; stopsAfterSleepNotice = false
        if let channel = realtime {
            transitioning = true
            await announceStop(model?.shuttingDown != true ? .disabled : model?.restartRequested == true ? .restarting : .shutdown, over: channel)
            transitioning = wasTransitioning
        }
        realtime?.stop(); realtime = nil
        connectionState = .stopped
        cancelPublication(); commandWork.cancel(); liveWork.cancel(); modelChanges = nil
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers = []
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        powerSource = nil; liveMessages = [:]; liveActivity = [:]
        webLive = [:]; webCloud = []
        replies = [:]; endedReplies = [:]; sentActivity = [:]; sentWork = [:]; phoneChats = [:]
        invalidatePublishState()
        phonePresent = false; phoneActiveUntil = nil
        releaseSleepAssertion(); updateActivity()
        status = L10n.text("Удалённый доступ выключен. Очередь в облаке сохранена.", "Remote access disabled. Cloud queue retained.")
    }
    /// How long a stop waits for the last pending publication.
    private static let sleepFlushLimit: Duration = .seconds(2)
    /// Publishes the waiting change before the Mac leaves, best effort: a slow connection must not hold the stop.
    private func flushPendingPublicationBeforeStop() async {
        let started = ContinuousClock.now
        let (outcomes, signal) = AsyncStream.makeStream(of: String.self)
        let flush = Task {
            do {
                let outcome = try await publish(mode: .flush, allowWhileStopping: true)
                signal.yield(outcome == .superseded ? "failed" : outcome.rawValue)
            } catch {
                AppLog.remote.notice("Pending flush not sent: \(Self.logSummary(error), privacy: .public)")
                signal.yield("failed")
            }
        }
        flushTask = flush
        let limit = Task { try? await ContinuousClock().sleep(for: Self.sleepFlushLimit); signal.yield("timeout") }
        var outcome = "timeout"
        for await first in outcomes { outcome = first; break }
        limit.cancel()
        if outcome == "timeout" { flush.cancel(); publishGeneration &+= 1 }
        if flushTask == flush { flushTask = nil }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        AppLog.remote.notice("Pending flush outcome: \(outcome, privacy: .public), \(elapsed, privacy: .public) ms")
    }
    /// How long a stop waits for its last packet.
    private static let stopNoticeLimit: Duration = .seconds(1)
    /// Tells the open clients why the Mac leaves, best effort: a dead connection must not hold the stop.
    private func announceStop(_ reason: RemoteHostStopReason, over channel: RemoteRealtime) async {
        guard hasListeners(channel) else { return }
        let packet = reason.packet(device: device, at: WorkspaceModel.remoteTimestampFormatter.string(from: Date()))
        let (done, signal) = AsyncStream.makeStream(of: Void.self)
        Task {
            do { try await channel.sendLive(packet) } catch { AppLog.remote.notice("Stop notice not sent: \(Self.logSummary(error), privacy: .public)") }
            signal.finish()
        }
        let limit = Task { try? await ContinuousClock().sleep(for: Self.stopNoticeLimit); signal.finish() }
        for await _ in done {}
        limit.cancel()
    }
    private func hasListeners(_ channel: RemoteRealtime) -> Bool { channel.canSendPackets && !channel.presence.livePhones.isEmpty }
    private func observePowerAndSleep() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.systemWillSleep() }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.systemDidWake() }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.displayDidWake() }
        })
        powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let host = Unmanaged<MobileRemoteHost>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak host] in
                guard let host, host.enabled, !host.sleeping else { return }
                host.updateSleepAssertion()
            }
        }, Unmanaged.passUnretained(self).toOpaque()).takeRetainedValue()
        if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
    }
    func systemWillSleep() {
        guard enabled else { return }
        AppLog.remote.notice("Mac goes to sleep, remote channel stops")
        let shouldFlush = !sleeping && !stopping && connectionState == .connected && publication.hasPendingWork
        sleeping = true; cancelPublication(); commandWork.cancel(); hostLoad.stop()
        let channel = realtime
        if shouldFlush || channel.map(hasListeners) == true {
            stopsAfterSleepNotice = true
            Task {
                if shouldFlush { await flushPendingPublicationBeforeStop() }
                // The Mac can wake during the flush: the channel then runs again and must not announce a stop.
                guard sleeping, stopsAfterSleepNotice else { return }
                if let channel { await announceStop(.sleep, over: channel) }
                if stopsAfterSleepNotice { stopsAfterSleepNotice = false; channel?.stop(reason: .sleep) }
            }
        } else { channel?.stop(reason: .sleep) }
        releaseSleepAssertion(); updateActivity()
    }
    func systemDidWake() {
        guard enabled else { return }
        AppLog.remote.notice("Mac woke, remote channel starts")
        // The Mac slept before the flush or the notice went out; the new connection publishes everything again.
        if stopsAfterSleepNotice {
            stopsAfterSleepNotice = false
            flushTask?.cancel(); publishGeneration &+= 1
            realtime?.stop(reason: .sleep)
        }
        sleeping = false; updateSleepAssertion(); updateActivity(); realtime?.start()
    }
    /// The Mac kept running with its display off; someone is back, so a dead connection must not wait for the next heartbeat.
    func displayDidWake() {
        guard enabled, !sleeping else { return }
        AppLog.remote.notice("Display woke, checking the remote channel (state: \(String(describing: self.realtime?.state), privacy: .public))")
        realtime?.probe()
    }
    private func updateActivity() {
        if enabled, !sleeping {
            activity = activity ?? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Switchboard Remote Access")
        } else if let current = activity {
            ProcessInfo.processInfo.endActivity(current); activity = nil
        }
    }
    func forgetCloudCopy() async {
        await turnOff(flushPending: false)
        do {
            let client = try connectionClient()
            try await client.deleteDevice(device)
            try await client.signOut()
            status = L10n.text("Облачная копия и очередь удалены", "Cloud copy and queue deleted")
        } catch { fail(error.localizedDescription) }
    }
    private func updateSleepAssertion() {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let onAC = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String == kIOPSACPowerValue
        if onAC && assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Switchboard Remote Access" as CFString, &assertion)
        } else if !onAC { releaseSleepAssertion() }
    }
    /// The sleep notice is on its way and the channel stops after it.
    private var stopsAfterSleepNotice = false
    private func releaseSleepAssertion() {
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }
}

struct MobileRemoteSettings: View {
    @ObservedObject var host: MobileRemoteHost
    @ObservedObject var model: WorkspaceModel
    @State private var confirmingDelete = false
    var body: some View {
        AppSettingsCard(L10n.text("Телефон и веб · Supabase", "Phone & web · Supabase")) {
            Group {
            TextField("Supabase URL", text: $host.url).textFieldStyle(.roundedBorder)
            SecureField(L10n.text("Публичный ключ", "Public key"), text: $host.key).textFieldStyle(.roundedBorder)
            TextField(L10n.text("Почта Supabase", "Supabase email"), text: $host.email).textFieldStyle(.roundedBorder)
            SecureField(L10n.text("Пароль Supabase", "Supabase password"), text: $host.password).textFieldStyle(.roundedBorder)
            }.disabled(host.enabled || host.transitioning)
            if host.needsReauth {
                // The fields above are locked while access is on.
                Label(host.enabled
                      ? L10n.text("Сессия Supabase истекла. Нажми «Выключить доступ», введи выше почту и пароль Supabase, затем нажми «Включить и обработать очередь».",
                                  "Your Supabase session expired. Click “Disable access”, enter your Supabase email and password above, then click “Enable and process queue”.")
                      : L10n.text("Сессия Supabase истекла. Введи выше почту и пароль Supabase, затем нажми «Включить и обработать очередь».",
                                  "Your Supabase session expired. Enter your Supabase email and password above, then click “Enable and process queue”."),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.ui(.caption)).foregroundStyle(AppPalette.problem).fixedSize(horizontal: false, vertical: true)
            }
            Text(L10n.text("В вебе видны все проекты, скрытые - отдельным списком.", "The web shows every project; hidden ones are in a separate list."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Toggle(L10n.text("Редкие обновления, пока телефон не используется", "Infrequent updates while the phone is not in use"), isOn: $host.quietPublishing)
                .toggleStyle(.switch).pointingHandCursor()
            if host.quietPublishing {
                AppLabeledSelect(
                    title: L10n.text("Интервал без телефона", "Interval without the phone"),
                    selection: $host.quietIntervalMinutes,
                    options: MobileRemoteHost.quietIntervalChoices.map { minutes in
                        AppSelectOption(value: minutes, title: L10n.text("\(minutes) мин", "\(minutes) min"))
                    }
                )
            }
            DisclosureGroup(L10n.text("Что передаётся в облако и как работает синхронизация", "What is shared & how sync works")) {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    Text(L10n.text("Если Связка ключей на Mac запрашивает доступ для Switchboard, выбери «Разрешать всегда». После обновления приложения macOS может запросить его снова.", "If Keychain asks to allow Switchboard access, choose Always Allow. macOS may ask again after an app update."))
                    Text(L10n.text("Передаются все проекты, включая скрытые: названия, последние сообщения и запросы подтверждения. Фото с телефона удаляются из облака примерно через час после обработки, а с Mac — через час после завершения чата. Учётные данные агентов и прочие вложения Mac не передаются.", "All projects are sent, hidden ones included: names, recent messages, and approval requests. Phone photos are removed from the cloud about an hour after handling, and from Mac an hour after the chat goes idle. Agent credentials and other Mac attachments are never shared."))
                    Text(L10n.text("Чаты списка телефона передают последние \(WebChats.phoneMessageLimit) сообщений (до 100 000 символов). Веб-чаты передают до 500 сообщений и удаляются из облака через 15 дней без активности, оставаясь на Mac.", "Phone-list chats share the latest \(WebChats.phoneMessageLimit) messages (up to 100,000 chars). Web chats share up to 500 messages and leave the cloud after 15 idle days while staying on Mac."))
                    Text(L10n.text("Пока телефон активен (и час после), обновления уходят каждую секунду; иначе — раз в выбранный интервал. Текст ответа приходит в открытый чат сразу, а в базу записывается готовым сообщением. На питании от сети Mac не засыпает, пока доступ включён.", "While the phone is active (and for an hour after), updates sync every second; otherwise once per chosen interval. Reply text reaches the open chat at once and is stored in the cloud when the message is finished. On external power, Mac stays awake while access is enabled."))
                }
                .font(.ui(.caption)).foregroundStyle(.secondary)
                .padding(.top, .ui(6))
            }
            .font(.ui(.caption)).foregroundStyle(.secondary)
            HStack(spacing: .ui(8)) {
                if host.enabled {
                    Button(L10n.text("Выключить доступ", "Disable access")) { Task { await host.turnOff() } }
                        .buttonStyle(AppButtonStyle(compact: true))
                } else {
                    Button(L10n.text("Включить и обработать очередь", "Enable and process queue")) { Task { await host.enable(model: model) } }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                        .disabled(host.transitioning)
                }
                Button(L10n.text("Удалить облачную копию и очередь", "Delete cloud copy and queue"), role: .destructive) { confirmingDelete = true }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .foregroundStyle(AppPalette.problem)
                    .confirmationDialog(L10n.text("Удалить облачную копию и очередь?", "Delete the cloud copy and queue?"),
                                        isPresented: $confirmingDelete, titleVisibility: .visible) {
                        Button(L10n.text("Удалить", "Delete"), role: .destructive) { Task { await host.forgetCloudCopy() } }
                        Button(L10n.text("Отмена", "Cancel"), role: .cancel) {}
                    } message: {
                        Text(L10n.text("Доступ с телефона выключится, а команды в очереди будут потеряны. Потом нужно будет снова войти в Supabase.",
                                       "Phone access stops and queued commands are lost. You will need to sign in to Supabase again."))
                    }
            }
            Divider()
            MobilePushSettings(host: host, push: host.push)
            if !host.status.isEmpty {
                Text(host.status).font(.ui(.caption)).foregroundStyle(host.statusFailed ? AppPalette.problem : Color.primary).textSelection(.enabled)
            }
        }
        .task { host.prepareConnection() }
    }
}

struct MobilePushSettings: View {
    @ObservedObject var host: MobileRemoteHost
    @ObservedObject var push: MobilePushCenter
    var body: some View {
        Group {
            Text(L10n.text("Web Push-уведомления", "Web Push notifications")).font(.ui(.headline))
            Toggle(L10n.text("Отправлять уведомления", "Send notifications"), isOn: $host.pushEnabled)
                .toggleStyle(.switch).pointingHandCursor()
            Text(L10n.text("Ключ VAPID создаётся на Mac автоматически.", "A VAPID key is generated on your Mac automatically."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Toggle(L10n.text("Только пока я отошёл от Mac", "Only while I am away from the Mac"), isOn: $host.pushOnlyAway).pointingHandCursor()
            Toggle(L10n.text("Включать название чата и текст", "Include chat title and text"), isOn: $host.pushDetail).pointingHandCursor()
            Text(L10n.text("Web Push шифруется до браузера. По умолчанию передаются только тип события и название проекта.", "Web Push is end-to-end encrypted to the browser. By default, only the event type and project name are sent."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Button(L10n.text("Отправить тестовое уведомление", "Send test notification")) { push.test() }
                .disabled(!host.enabled || !host.pushEnabled)
            if !push.status.isEmpty { Text(push.status).font(.ui(.caption)).textSelection(.enabled) }
        }
    }
}

extension VerificationQueueObserver {
    var hostLoadQueue: RemoteHostLoad.Queue {
        snapshots.values.reduce(into: .init()) { queue, snapshot in
            guard let status = snapshot.status else { return }
            queue.add(status, forceReleasedSlotIDs: snapshot.forceReleasedSlotIDs, removedWaitlistIDs: snapshot.removedWaitlistIDs)
        }
    }
}
