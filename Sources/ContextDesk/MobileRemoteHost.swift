import Foundation
import SwiftUI
import ContextCore
import ContextTranscript
import AgentContract
import Combine
import IOKit.pwr_mgt
import IOKit.ps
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
    @Published var attachmentsEnabled = false { didSet { saveConfig(); requestPublication(immediate: true) } }
    private var attachmentsReady = false
    @Published var projects: Set<String> = []
    @Published var autoEnable = true { didSet { if autoEnable != oldValue { saveConfig() } } }
    /// Without a phone around, model changes reach the cloud at most once per `quietIntervalMinutes`; a phone that
    /// appears (or a command it sends) opens an active window with the usual one-second cadence.
    @Published var quietPublishing = true { didSet { if quietPublishing != oldValue { saveConfig() } } }
    @Published var quietIntervalMinutes = MobileRemoteHost.defaultQuietIntervalMinutes {
        didSet { if quietIntervalMinutes != oldValue { saveConfig() } }
    }
    @Published private(set) var enabled = false
    @Published private(set) var transitioning = false
    /// Any new status clears the failure mark; `fail` sets it again.
    @Published private(set) var status = "" { didSet { statusFailed = false } }
    /// The status text reports an error rather than progress.
    @Published private(set) var statusFailed = false
    @Published private(set) var connectionState: RemoteConnectionState = .stopped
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
        guard let chat = model?.chat(chatID), !chat.isArchived,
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
    private let commandWork = RemoteEventWork()
    private var modelChanges: AnyCancellable?
    private weak var model: DeskModel?
    private var lastPublished: RemoteSnapshot?
    private var lastPublishedDevice: String?
    /// Monotonic counter bumped on every publish start, reconnect, disable, or device change so stale network ACKs
    /// cannot overwrite newer published state.
    private(set) var publishGeneration: UInt64 = 0
    private nonisolated static let webWorkQueue = DispatchQueue(label: "local.daniil.switchboard.mobile-remote-web", qos: .utility)
    struct WebMessageInput: Equatable, Sendable {
        var id: String
        var role: String
        var text: String
        var turnID: String?
    }
    private struct WebMessageDigest: Equatable, Sendable {
        var seq: Int
        var hash: Int
    }
    private struct WebChatCacheKey: Equatable, Sendable {
        var limit: Int
        var projectID: UUID
        var nativeSession: AgentSessionReference?
        var attachmentsEnabled: Bool
        var attachmentsReady: Bool
        var webImagesReady: Bool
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
    private var workspaceObservers: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private var sleeping = false
    /// The cloud schema accepts answers, queued and interrupt-and-send messages; checked on every subscription.
    private var interactionsReady = false
    /// The cloud schema carries web chats (`WebChats`); checked on every subscription.
    private var webReady = false
    private var webImagesReady = false
    /// Set by the app delegate: queues the idle-time restart (`AppRestartController.enqueueRestart`).
    var requestRestart: (() -> Void)?
    private let imagePreviews = RemoteGeneratedImagePreviews()
    /// Chat ID -> full text of messages streamed while the chat is not open on the desktop.
    private var webLive: [String: [(id: String, role: String, text: String)]] = [:]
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
    private let configFile: URL
    private let setupFile: URL
    private let journal = RemoteJournal(file: Locations.root.appendingPathComponent("mobile-remote-journal.json"))
    private var device = UUID().uuidString.lowercased()
    /// Whether access should come back on the next launch: set by enabling, cleared only when the user turns it off.
    private var active = false
    /// A phone is tracked in the channel right now.
    private(set) var phonePresent = false
    /// End of the active window opened by the last phone presence or command; nil when none was seen.
    private(set) var phoneActiveUntil: Date?
    private struct Config: Codable {
        var url: String; var key: String; var device: String; var projects: Set<String>
        var attachmentsEnabled: Bool?
        var autoEnable: Bool?; var active: Bool?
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
            url = config.url; key = config.key; device = config.device; projects = config.projects
            attachmentsEnabled = config.attachmentsEnabled ?? false
            autoEnable = config.autoEnable ?? true; active = config.active ?? true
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
        Config(url: url, key: key, device: device, projects: projects, attachmentsEnabled: attachmentsEnabled, autoEnable: autoEnable, active: active,
               quietPublishing: quietPublishing, quietIntervalMinutes: quietIntervalMinutes,
               pushEnabled: pushEnabled, pushDetail: pushDetail, pushOnlyAway: pushOnlyAway)
    }
    /// A Supabase connection is entered; without it a project cannot be shown on the phone.
    var configured: Bool { !url.isEmpty && !key.isEmpty }
    /// The project set can change only while access is off, as in Settings; the snapshot and command checks read it live.
    var projectsEditable: Bool { !enabled && !transitioning }
    /// Project settings → Phone: shows or hides one project and saves the choice at once.
    /// Returns false (and changes nothing) while access is on or switching.
    @discardableResult func setProject(_ id: UUID, shown: Bool) -> Bool {
        guard projectsEditable else { return false }
        let key = id.uuidString
        guard projects.contains(key) != shown else { return true }
        if shown { projects.insert(key) } else { projects.remove(key) }
        saveConfig()
        return true
    }
    private func fail(_ message: String) {
        status = message; statusFailed = true
    }
    // Called once from app boot, so tests and background model instances never connect.
    func restoreOnLaunch(model: DeskModel) async {
        guard autoEnable, active, !url.isEmpty, !key.isEmpty, !projects.isEmpty else { return }
        await enable(model: model)
    }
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
                status = L10n.text("Подключение подготовлено. Выберите проекты и включите доступ.", "Connection prepared. Select projects and enable access.")
            }
        } catch { fail(error.localizedDescription) }
    }
    func enable(model: DeskModel) async {
        guard !enabled, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }
        do {
            let client = try connectionClient()
            if !password.isEmpty { try await client.signIn(email: email, password: password); password = "" }
            _ = try await client.owner()
            active = true
            try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(currentConfig()).write(to: configFile, options: .atomic)
            api = client; self.model = model; enabled = true
            invalidatePublishState()
            let channel = RemoteRealtime(role: "mac", device: device, credentials: { try await client.realtimeCredentials() }) { [weak self] in
                try await client.checkRealtimeSchema()
                guard let self, self.enabled, !self.sleeping else { throw CancellationError() }
                // A new subscription always reconciles current local state and uploads web chats in full again.
                self.invalidatePublishState()
                async let attachments = client.attachmentSchemaReady()
                async let interactions = (try? await client.supportsInteractions()) ?? false
                async let web = (try? await client.supportsWeb()) ?? false
                async let webImages = (try? await client.supportsWebImages()) ?? false
                self.attachmentsReady = await attachments
                self.interactionsReady = await interactions
                self.webReady = await web
                self.webImagesReady = await webImages
                self.webCloud = self.webReady ? Set(try await client.webChats(device: self.device)) : []
                try await self.publishCurrent()
            }
            realtime = channel
            channel.onVoice = { [weak self] in self?.receiveVoice($0) }
            channel.onState = { [weak self] value in
                guard let self else { return }
                if value != .connected { endVoice() }
                connectionState = value; status = value.text
                if value == .failed || value == .authenticationRequired { statusFailed = true }
                AppLog.remote.notice("Remote connection: \(String(describing: value), privacy: .public)")
                if value == .connecting { publication.cancel() }
                if value == .connected { requestPublication(immediate: true); requestCommands() }
            }
            channel.onError = { [weak self] error in
                AppLog.remote.error("Remote channel error: \(error.localizedDescription, privacy: .public)")
                self?.fail(error.localizedDescription)
            }
            channel.onChange = { [weak self] event in
                guard let self, event.device.lowercased() == device.lowercased(), event.entity == "command" else { return }
                // Finishing/rejecting an earlier command can unblock a queued send.
                requestCommands()
            }
            channel.onPresence = { [weak self] peers in
                guard let self else { return }
                notePhonePresence(!peers.phones.isEmpty)
                if phonePresent { requestPublication(immediate: true) }
            }
            modelChanges = model.changes.merge(with: model.transcript.objectWillChange.map { _ in () }).sink { [weak self] _ in self?.requestPublication() }
            observePowerAndSleep()
            updateSleepAssertion()
            channel.start()
            configurePush()
        } catch { password = ""; fail(error.localizedDescription) }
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
            let shared = Set(model.state.chats.filter { !$0.isArchived && projects.contains($0.projectID.uuidString) }.map(\.id))
            return model.pending.filter { shared.contains($0.threadID) }.count
                + model.settingsProposals.filter { $0.requestingChat(in: model.state.chats).map { shared.contains($0.id) } == true }.count
                + model.handoffProposals.filter { shared.contains($0.sourceChatID) }.count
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
    func withdrawPushChat(_ chat: String) {
        guard let model else { return }
        let events = Set(model.pending.filter { $0.threadID == chat }.map(\.id))
            .union(model.settingsProposals.filter { $0.requestingChat(in: model.state.chats)?.id == chat }
                .map { DeskModel.settingsProposalNoticeID($0.id) })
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

    func attachForTesting(model: DeskModel, api: RemoteAPI, device: String? = nil, webReady: Bool = true,
                          attachmentsReady: Bool = false, interactionsReady: Bool = true, webImagesReady: Bool = true) {
        if let device, device != self.device {
            self.device = device
            invalidatePublishState()
        }
        self.model = model
        self.api = api
        self.enabled = true
        self.sleeping = false
        self.webReady = webReady
        self.attachmentsReady = attachmentsReady
        self.interactionsReady = interactionsReady
        self.webImagesReady = webImagesReady
    }

    func publishCurrentNow() async throws {
        try await publishCurrent()
    }

    private func publishCurrent() async throws {
        guard enabled, !sleeping, let model, let api else { throw CancellationError() }
        if lastPublishedDevice != nil && lastPublishedDevice != device {
            invalidatePublishState()
        }
        publishGeneration &+= 1
        let generation = publishGeneration
        let targetDevice = device
        var snapshot = await model.remoteSnapshot(projects: projects)
        try Task.checkCancellation()
        guard generation == publishGeneration, enabled, !sleeping else { return }
        for index in snapshot.chats.indices {
            let chat = snapshot.chats[index].id
            if attachmentsEnabled, let record = model.chat(chat),
               let project = model.project(record.projectID) {
                let jobs = await RemoteAttachmentInbox.loadStatuses(project: project.id, root: record.workingDirectory(in: project), chat: chat)
                try Task.checkCancellation()
                guard generation == publishGeneration, enabled, !sleeping else { return }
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
        }
        // Snapshots remain bounded even when several chats contain generated images.
        var imageBudget = 512 * 1024
        for index in snapshot.chats.indices {
            let chat = model.chat(snapshot.chats[index].id)
            let session = chat?.nativeSession
            let scope = attachmentsEnabled && attachmentsReady ? chat.map { $0.projectID.uuidString + "/" + $0.id } : nil
            for messageIndex in snapshot.chats[index].messages.indices.reversed() {
                let message = snapshot.chats[index].messages[messageIndex]
                let previews: RemoteGeneratedImagePreviews.Result
                if message.role == "user", let project = UUID(uuidString: snapshot.chats[index].project) {
                    previews = await imagePreviews.received(text: message.text, project: project, chat: snapshot.chats[index].id,
                                                            originals: attachmentsEnabled)
                } else if message.role == "assistant" {
                    previews = await imagePreviews.previews(text: message.text, session: session, scope: scope,
                                                            maxCount: 4, maxPerImageBytes: 64 * 1024)
                } else { continue }
                try Task.checkCancellation()
                guard generation == publishGeneration, enabled, !sleeping else { return }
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
            snapshot.projects[index].attachmentVersion = attachmentsReady && attachmentsEnabled ? 1 : nil
            snapshot.projects[index].canUseWeb = webReady ? true : nil
            if !webReady { snapshot.projects[index].canSearchChats = nil }
        }
        Self.applyInteractionSchema(interactionsReady, to: &snapshot)
        for index in snapshot.chats.indices where snapshot.chats[index].running {
            if let action = liveActivity[snapshot.chats[index].id] { snapshot.chats[index].activity = action }
        }
        liveMessages = liveMessages.filter { key, _ in snapshot.chats.contains { $0.id == key } }
        liveActivity = liveActivity.filter { key, _ in snapshot.chats.contains { $0.id == key && $0.running } }
        // Before the snapshot check: a long message keeps growing after its clipped snapshot copy stopped changing.
        try await publishWeb(&snapshot, model: model, api: api, generation: generation, targetDevice: targetDevice)
        guard generation == publishGeneration, enabled, !sleeping else { return }
        let previousPublished = lastPublishedDevice == targetDevice ? lastPublished : nil
        guard snapshot != previousPublished else { return }
        let owner = try await api.owner()
        try Task.checkCancellation()
        guard generation == publishGeneration, enabled, !sleeping else { return }
        try await api.publishChanges(RemoteDevice(id: targetDevice, owner: owner, snapshot: snapshot), previous: previousPublished)
        try Task.checkCancellation()
        guard generation == publishGeneration, enabled, !sleeping, device == targetDevice else { return }
        lastPublished = snapshot
        lastPublishedDevice = targetDevice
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
                let messages = zip(list, seqs).map { RemoteWebMessage(id: $0.id, seq: $1, role: $0.role, fullText: $0.text) }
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
    private func publishWeb(_ snapshot: inout RemoteSnapshot, model: DeskModel, api: RemoteAPI,
                            generation: UInt64, targetDevice: String) async throws {
        guard webReady else { return }
        let slideRevision = await RemoteSlideArchive.shared.revision
        guard generation == publishGeneration, enabled, !sleeping else { return }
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
            guard generation == publishGeneration, enabled, !sleeping else { return }
            shown.insert(id)
            guard !webRejected.contains(id) else { continue }
            let previous = webPublished[id]
            let previousSeqs = previous?.messages.mapValues(\.seq) ?? [:]
            let storedInputs = stored.map { WebMessageInput(id: $0.id, role: $0.kind, text: $0.text, turnID: $0.turnID) }
            let liveInputs: [WebMessageInput] = (id != model.chatID ? webLive[id] : nil)?.map {
                WebMessageInput(id: $0.id, role: $0.role, text: $0.text, turnID: nil)
            } ?? []
            let cacheKey = WebChatCacheKey(
                limit: limit,
                projectID: chat.projectID,
                nativeSession: chat.nativeSession,
                attachmentsEnabled: attachmentsEnabled,
                attachmentsReady: attachmentsReady,
                webImagesReady: webImagesReady,
                previousSeqs: previousSeqs,
                stored: storedInputs,
                live: liveInputs,
                slideRevision: slideRevision
            )
            let messages: [RemoteWebMessage]
            let current: [String: WebMessageDigest]
            if let cached = webPublishCache[id], cached.key == cacheKey {
                messages = cached.messages
                current = cached.current
            } else {
                let prepared = await Self.prepareWebMessages(stored: storedInputs, live: liveInputs, limit: limit, previousSeqs: previousSeqs)
                try Task.checkCancellation()
                guard generation == publishGeneration, enabled, !sleeping else { return }
                var built = prepared.messages
                let scope = attachmentsEnabled && attachmentsReady ? chat.projectID.uuidString + "/" + id : nil
                for messageIndex in built.indices {
                    let message = built[messageIndex]
                    let previews: RemoteGeneratedImagePreviews.Result
                    if message.role == "user" {
                        previews = await imagePreviews.received(text: prepared.list[messageIndex].text, project: chat.projectID, chat: id,
                                                                originals: attachmentsEnabled)
                    } else if message.role == "assistant" {
                        previews = await imagePreviews.previews(text: message.text, session: chat.nativeSession,
                                                              scope: scope, turn: prepared.turnByMessage[message.id],
                                                              maxCount: scope == nil ? 4 : 16, maxPerImageBytes: 160 * 1024)
                    } else { continue }
                    try Task.checkCancellation()
                    guard generation == publishGeneration, enabled, !sleeping else { return }
                    if webImagesReady {
                        built[messageIndex].images = previews.images.isEmpty ? nil : previews.images
                        built[messageIndex].imageError = previews.failed ? true : nil
                    } else if !previews.images.isEmpty || previews.failed {
                        built[messageIndex].text = RemoteMessage.clip(built[messageIndex].text + "\n\n" + L10n.text(
                            "Для показа изображения в браузере обновите облачную схему Switchboard (web images).",
                            "To show this image in the browser, update the Switchboard cloud schema (web images)."), limit: RemoteWebMessage.textLimit)
                    }
                }
                let digests = await Self.hashWebMessages(built)
                try Task.checkCancellation()
                guard generation == publishGeneration, enabled, !sleeping else { return }
                messages = built
                current = digests
                webPublishCache[id] = WebChatCacheEntry(key: cacheKey, messages: built, current: digests)
            }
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
                    guard generation == publishGeneration, enabled, !sleeping else { return }
                }
            } catch let failure as RemoteFailure where failure.refusedRows {
                guard generation == publishGeneration else { return }
                AppLog.remote.error("Full text of chat \(id, privacy: .public) refused by the cloud (\(failure.localizedDescription, privacy: .public)); its clipped text stays")
                webRejected.insert(id); snapshot.chats[index].webMessages = nil
                continue
            }
            guard generation == publishGeneration else { return }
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
    func phoneActive(now: Date = Date()) -> Bool {
        phonePresent || phoneActiveUntil.map { now < $0 } == true
    }
    /// Coalescing delay for a model-change publication: one second while a phone is active (or quiet publishing
    /// is off), otherwise the quiet interval. The cloud copy still receives every change, just later.
    func publicationDelay(now: Date = Date()) -> Duration {
        guard quietPublishing, !phoneActive(now: now) else { return Self.publicationInterval }
        return .seconds(60 * quietIntervalMinutes)
    }
    func notePhonePresence(_ present: Bool, now: Date = Date()) {
        if phonePresent || present { phoneActiveUntil = now.addingTimeInterval(Self.activeWindow) }
        phonePresent = present
    }
    func notePhoneActivity(now: Date = Date()) {
        phoneActiveUntil = now.addingTimeInterval(Self.activeWindow)
    }
    /// `immediate` publishes without the coalescing delay: a new connection, a phone that just appeared,
    /// or the outcome of a command the phone sent. A pending quiet-interval wait is cut short by it.
    func requestPublication(immediate: Bool = false) {
        guard enabled, !sleeping, connectionState == .connected else { return }
        publication.enqueue(delay: immediate ? .zero : publicationDelay(), operation: { [weak self] in
            try await self?.publishCurrent()
        }, failure: { [weak self] error in self?.realtime?.recover(from: error) })
    }
    func observe(_ event: AgentEvent, thread: String?) {
        guard enabled, let thread, let model,
              let chat = model.chat(thread), projects.contains(chat.projectID.uuidString) else { return }
        if webReady { observeWeb(event, thread: thread) }
        switch event.payload {
        case .item(let item) where item.kind == "activity":
            // Same one-line headline as the desktop working row.
            liveActivity[thread] = String(TranscriptScrollView.activityHeadline(item.text).prefix(RemoteChat.activityLimit))
        case .started:
            liveActivity[thread] = nil
        case .item(let item) where ["user", "assistant"].contains(item.kind):
            if item.kind == "assistant" { liveActivity[thread] = nil }
            let message = RemoteMessage(id: item.id, role: item.kind, fullText: item.text)
            var entries = liveMessages[thread] ?? []
            if let i = entries.firstIndex(where: { $0.id == item.id }) { entries[i] = message } else { entries.append(message) }
            liveMessages[thread] = Array(entries.suffix(20))
        case .delta(_, let id, let text):
            var entries = liveMessages[thread] ?? []
            liveActivity[thread] = nil
            if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].append(text) }
            else {
                var message = lastPublished?.chats.first(where: { $0.id == thread })?.messages.first(where: { $0.id == id })
                    ?? RemoteMessage(id: id, role: "assistant", text: "")
                message.append(text)
                entries.append(message)
            }
            liveMessages[thread] = Array(entries.suffix(20))
        default: break
        }
        requestPublication()
    }
    /// Full streamed text of a published chat's messages; the stored transcript replaces it once the chat saves.
    private func observeWeb(_ event: AgentEvent, thread: String) {
        var entries = webLive[thread] ?? []
        switch event.payload {
        case .item(let item) where ["user", "assistant"].contains(item.kind):
            if let i = entries.firstIndex(where: { $0.id == item.id }) { entries[i].text = item.text }
            else { entries.append((item.id, item.kind, item.text)) }
        case .delta(_, let id, let text):
            if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].text += text }
            else { entries.append((id, "assistant", text)) }
        default: return
        }
        webLive[thread] = Array(entries.suffix(20))
    }
    private func requestCommands() {
        guard enabled, !sleeping, connectionState == .connected else { return }
        commandWork.enqueue(operation: { [weak self] in
            guard let self, let api, let model else { return }
            while enabled, !sleeping {
                try Task.checkCancellation()
                let commands = try await api.claim(device: device)
                guard !commands.isEmpty else { return }
                for command in commands {
                    // Once claimed, an uncertain command is never requeued or redispatched.
                    try Task.checkCancellation()
                    var result = "rejected"
                    do {
                        guard projects.contains(command.project), command.device.lowercased() == device.lowercased(),
                              command.owner == (try await api.owner()),
                              interactionsReady || !RemoteCommand.interactionKinds.contains(command.kind),
                              webReady || !(RemoteCommand.webKinds.contains(command.kind) || command.createsWebChat) else { throw RemoteFailure.invalidCommand }
                        try await journal.begin(command)
                        if command.attachment_ids != nil {
                            guard attachmentsEnabled, attachmentsReady,
                                  command.createsChat || model.state.chats.contains(where: {
                                      $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived
                                  }) else { throw RemoteFailure.invalidCommand }
                            let local: RemoteCommand
                            do { local = try await RemoteAttachmentInbox.receive(command, api: api) }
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
                        else { result = try await model.executeRemote(command) }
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
    /// Publishes an archived generated-image original for Switchboard Web (`original:<id>`); the agent is not involved.
    private func answerFile(_ command: RemoteCommand, model: DeskModel, api: RemoteAPI) async throws -> String {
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
    func turnOff() async {
        active = false; saveConfig()
        await disable()
    }
    func disable() async {
        pushSetup?.cancel(); pushSetup = nil; push.reset()
        enabled = false; sleeping = false
        realtime?.stop(); realtime = nil
        publication.cancel(); commandWork.cancel(); modelChanges = nil
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers = []
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        powerSource = nil; liveMessages = [:]; liveActivity = [:]
        webLive = [:]; webCloud = []
        invalidatePublishState()
        phonePresent = false; phoneActiveUntil = nil
        releaseSleepAssertion()
        status = L10n.text("Удалённый доступ выключен. Очередь в облаке сохранена.", "Remote access disabled. Cloud queue retained.")
    }
    private func observePowerAndSleep() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sleeping = true; self.publication.cancel(); self.commandWork.cancel(); self.realtime?.stop(); self.releaseSleepAssertion()
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enabled else { return }
                self.sleeping = false; self.updateSleepAssertion(); self.realtime?.start()
            }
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
    func forgetCloudCopy() async {
        await turnOff()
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
    private func releaseSleepAssertion() {
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }
}

struct MobileRemoteSettings: View {
    @ObservedObject var host: MobileRemoteHost
    @ObservedObject var model: DeskModel
    @State private var confirmingDelete = false
    var body: some View {
        DeskSettingsCard(L10n.text("Телефон и веб · Supabase", "Phone & web · Supabase")) {
            Group {
            Toggle(L10n.text("Принимать оригиналы файлов", "Accept original files"), isOn: $host.attachmentsEnabled)
                .toggleStyle(.switch)
            TextField("Supabase URL", text: $host.url).textFieldStyle(.roundedBorder)
            SecureField(L10n.text("Публичный ключ", "Public key"), text: $host.key).textFieldStyle(.roundedBorder)
            TextField(L10n.text("Почта Supabase", "Supabase email"), text: $host.email).textFieldStyle(.roundedBorder)
            SecureField(L10n.text("Пароль Supabase", "Supabase password"), text: $host.password).textFieldStyle(.roundedBorder)
            }.disabled(host.enabled || host.transitioning)
            // Projects are chosen in each project's settings; the stored selection is unchanged.
            LabeledContent(L10n.text("Проектов на телефоне", "Projects on the phone"),
                           value: String(model.state.projects.filter { host.projects.contains($0.id.uuidString) }.count))
            Text(L10n.text("Какие проекты показывать, выбирается в настройках каждого проекта → Телефон.", "Choose which projects appear in each project’s settings → Phone."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Toggle(L10n.text("Включать доступ при запуске приложения", "Enable access when the app launches"), isOn: $host.autoEnable)
                .toggleStyle(.switch)
            Toggle(L10n.text("Редкие обновления, пока телефон не используется", "Infrequent updates while the phone is not in use"), isOn: $host.quietPublishing)
                .toggleStyle(.switch)
            if host.quietPublishing {
                DeskLabeledSelect(
                    title: L10n.text("Интервал без телефона", "Interval without the phone"),
                    selection: $host.quietIntervalMinutes,
                    options: MobileRemoteHost.quietIntervalChoices.map { minutes in
                        DeskSelectOption(value: minutes, title: L10n.text("\(minutes) мин", "\(minutes) min"))
                    }
                )
            }
            DisclosureGroup(L10n.text("Что передаётся в облако и как работает синхронизация", "What is shared & how sync works")) {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    Text(L10n.text("Если Связка ключей на Mac запрашивает доступ для Switchboard, выбери «Разрешать всегда». После обновления приложения macOS может запросить его снова.", "If Keychain asks to allow Switchboard access, choose Always Allow. macOS may ask again after an app update."))
                    Text(L10n.text("Передаются только выбранные проекты: названия, последние сообщения и запросы подтверждения. Фото с телефона удаляются из облака примерно через час после обработки, а с Mac — через час после завершения чата. Учётные данные агентов и прочие вложения Mac не передаются.", "Only selected projects are sent: names, recent messages, and approval requests. Phone photos are removed from the cloud about an hour after handling, and from Mac an hour after the chat goes idle. Agent credentials and other Mac attachments are never shared."))
                    Text(L10n.text("Чаты списка телефона передают последние \(WebChats.phoneMessageLimit) сообщений (до 100 000 символов). Веб-чаты передают до 500 сообщений и удаляются из облака через 15 дней без активности, оставаясь на Mac.", "Phone-list chats share the latest \(WebChats.phoneMessageLimit) messages (up to 100,000 chars). Web chats share up to 500 messages and leave the cloud after 15 idle days while staying on Mac."))
                    Text(L10n.text("Пока телефон активен (и час после), обновления уходят каждую секунду; иначе — раз в выбранный интервал. На питании от сети Mac не засыпает, пока доступ включён.", "While the phone is active (and for an hour after), updates sync every second; otherwise once per chosen interval. On external power, Mac stays awake while access is enabled."))
                }
                .font(.ui(.caption)).foregroundStyle(.secondary)
                .padding(.top, .ui(6))
            }
            .font(.ui(.caption)).foregroundStyle(.secondary)
            HStack(spacing: .ui(8)) {
                if host.enabled {
                    Button(L10n.text("Выключить доступ", "Disable access")) { Task { await host.turnOff() } }
                        .buttonStyle(DeskButtonStyle(compact: true))
                } else {
                    Button(L10n.text("Включить и обработать очередь", "Enable and process queue")) { Task { await host.enable(model: model) } }
                        .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                        .disabled(host.projects.isEmpty || host.transitioning)
                }
                Button(L10n.text("Удалить облачную копию и очередь", "Delete cloud copy and queue"), role: .destructive) { confirmingDelete = true }
                    .buttonStyle(DeskButtonStyle(compact: true))
                    .foregroundStyle(DeskPalette.problem)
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
                Text(host.status).font(.ui(.caption)).foregroundStyle(host.statusFailed ? DeskPalette.problem : Color.primary).textSelection(.enabled)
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
                .toggleStyle(.switch)
            Text(L10n.text("Ключ VAPID создаётся на Mac автоматически.", "A VAPID key is generated on your Mac automatically."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Toggle(L10n.text("Только пока я отошёл от Mac", "Only while I am away from the Mac"), isOn: $host.pushOnlyAway)
            Toggle(L10n.text("Включать название чата и текст", "Include chat title and text"), isOn: $host.pushDetail)
            Text(L10n.text("Web Push шифруется до браузера. По умолчанию передаются только тип события и название проекта.", "Web Push is end-to-end encrypted to the browser. By default, only the event type and project name are sent."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Button(L10n.text("Отправить тестовое уведомление", "Send test notification")) { push.test() }
                .disabled(!host.enabled || !host.pushEnabled)
            if !push.status.isEmpty { Text(push.status).font(.ui(.caption)).textSelection(.enabled) }
        }
    }
}
