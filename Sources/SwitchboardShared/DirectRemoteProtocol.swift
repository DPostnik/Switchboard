import CryptoKit
import Foundation

/// Names both ends of the Direct Tailscale connection use: the Mac Studio server, the MacBook bridge and `Web/`.
public enum DirectRemoteProtocol {
    public static let protocolVersion = 1

    // MARK: Web session
    public static let sessionCookieName = "sb_direct_session"
    public static let originTokenHeader = "X-Switchboard-Origin-Token"
    /// The `<meta>` tag the server adds to `index.html`; its content is the environment id.
    public static let directMetaName = "switchboard-direct"

    // MARK: bridge requests
    public static let bridgeIDHeader = "X-Switchboard-Bridge-Id"
    public static let timestampHeader = "X-Switchboard-Timestamp"
    public static let nonceHeader = "X-Switchboard-Nonce"
    public static let signatureHeader = "X-Switchboard-Sig"
    public static let serverSignatureHeader = "X-Switchboard-Server-Sig"
    /// `1` on every answer that refuses a preview tunnel; the body has a `DirectTunnelRefusal` code.
    public static let tunnelPortRefusedHeader = "X-Switchboard-Tunnel-Port-Refused"

    // MARK: previews
    /// WebSocket with raw TCP bytes, `?port=<N>`. Bridges only.
    public static let previewTunnelPath = "/api/preview/tunnel"
    /// `POST`, bridges only.
    public static let previewEnsurePath = "/api/v1/preview/ensure"
    /// `POST`, bridges only.
    public static let previewApprovePath = "/api/v1/preview/approve-port"
    /// `POST`, browsers and bridges.
    public static let stopDevServerPath = "/api/v1/preview/stop-dev-server"

    // MARK: bridge relay
    /// `POST`, browsers only: `DirectBridgeLinkRequest`.
    public static let bridgeLinkPath = "/api/v1/bridge/link"
    /// `POST`, browsers only: `DirectBridgeOpenRequest`.
    public static let bridgeOpenPath = "/api/v1/bridge/open"
    /// `GET`, browsers only: the bridge app as a zip.
    public static let bridgeDownloadPath = "/api/v1/bridge/download"
    /// `GET`, bridges only, `?chat=<ID>`: a `DirectBridgeTerminalTarget` for a `switchboard://terminal` link.
    public static let bridgeTerminalTargetPath = "/api/v1/bridge/terminal-target"

    // MARK: dangerous actions
    /// `POST`, browsers only: `DirectConfirmRequest`.
    public static let confirmActionPath = "/api/v1/confirm"
    /// `POST`, browsers only: `DirectExecuteActionRequest`.
    public static let executeActionPath = "/api/v1/actions/execute"
    /// `GET`, browsers only, `?path=<folder>`: the folders inside it, or inside the home folder. `mode` says what the folder is for.
    public static let foldersPath = "/api/v1/fs/folders"
    /// Values of `mode` that also offer the folders of existing projects; any other value means a new project.
    public static let folderModesWithProjects: Set<String> = ["folder", "relocate"]

    // MARK: files
    /// `GET` with the query of a `DirectMediaTokenResponse`; the link itself is the proof.
    public static let mediaSignedPath = "/api/v1/media-signed"
    /// `GET <path>/<token>/<file>`: an HTML page and the files of its folder; the token in the link is the proof.
    public static let htmlSignedPath = "/api/v1/html-signed"
    /// `GET <path>/<ID>/token`, browsers only: a `DirectMediaTokenResponse` for a video guide of the assistant.
    public static let assistantVideoGuidesPath = "/api/v1/assistant/video-guides"
    /// `GET` with the query of that answer; the link itself is the proof.
    public static let assistantVideoSignedPath = "/api/v1/assistant/video-signed"

    /// The pairing-code socket in the app's data folder; `scripts/direct-pair-code.sh` connects to it.
    public static let adminSocketName = "direct-admin.sock"
}

extension DirectRemoteProtocol {
    /// Control characters could forge terminal output or end a shell command early.
    public static func hasControlCharacters(_ text: String) -> Bool { text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F } }

    /// A command that may wait at a terminal prompt: the only control characters are line breaks and tabs.
    public static func isTerminalCommand(_ text: String) -> Bool {
        text.utf8.count <= 16 * 1024 && text.contains { !$0.isWhitespace }
            && !hasControlCharacters(String(text.unicodeScalars.filter { $0 != "\n" && $0 != "\t" }))
    }
}

/// The format of pairing codes.
public enum DirectPairCode {
    /// Crockford Base32: no I, L, O or U.
    public static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let length = 8

    /// Upper case, without separators, and with the letters people read as digits.
    public static func normalized(_ code: String) -> String {
        String(code.uppercased().compactMap { character -> Character? in
            switch character {
            case "-", " ": nil
            case "I", "L": "1"
            case "O": "0"
            default: character
            }
        })
    }
    /// Whether a normalized code can be one at all.
    public static func isValid(_ normalized: String) -> Bool { normalized.count == length && normalized.allSatisfy(alphabet.contains) }
}

/// Which Mac answers and which protocol it speaks.
public struct DirectRemoteEnvironmentInfo: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var webBuildId: String?

    public init(environmentId: String, protocolVersion: Int = DirectRemoteProtocol.protocolVersion, webBuildId: String? = nil) {
        self.environmentId = environmentId
        self.protocolVersion = protocolVersion
        self.webBuildId = webBuildId
    }
}

/// One line of JSON sent to the admin socket.
public struct DirectAdminRequest: Codable, Equatable, Sendable {
    public static let mintPairCode = "mint_pair_code"
    /// A plain string: a newer script may send an action this build does not know, and the server answers with an error.
    public var action: String

    public init(action: String) { self.action = action }
}

/// The one-line JSON answer: `pairCode` on success, otherwise a stable `error` code.
public struct DirectAdminResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var pairCode: String?
    public var error: String?

    public init(pairCode: String) { ok = true; self.pairCode = pairCode }
    public init(error: String) { ok = false; self.error = error }
}

// MARK: codes

/// Whether a MacBook bridge serves the browser that asks.
public enum DirectBridgeState: String, Codable, CaseIterable, Sendable {
    case online = "bridge_online"
    /// A bridge is connected, but this browser is not linked to it.
    case unlinked = "bridge_unlinked"
    case offline = "bridge_offline"
    case updateRequired = "bridge_update_required"
}

public enum DirectVersionStatus: String, Codable, CaseIterable, Sendable {
    case ok
    case bridgeTooOld = "bridge_too_old"
    case serverTooOld = "server_too_old"
}

/// Problems the Mac Studio reports once when it enters the state.
public enum DirectRemoteAlertCode: String, Codable, CaseIterable, Sendable {
    case tailscaleConflict = "direct_tailscale_conflict"
    case bindFailed = "direct_bind_failed"
    case funnelEnabled = "direct_funnel_enabled"
}

public enum DirectWebDistStatus: String, Codable, CaseIterable, Sendable {
    case ok
    case missing = "web_dist_missing"
    case stale = "web_dist_stale"
}

public enum DirectClientKind: String, Codable, Sendable { case web, bridge }

// MARK: messages

extension DirectRemoteProtocol {
    /// Every message of the `/api/v1` surface: ISO 8601 dates, sorted keys.
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// `web-build-info.json` of a web build.
public struct DirectWebBuildInfo: Codable, Equatable, Sendable {
    public var commit: String
    public var protocolVersion: Int
    public var webSourceHash: String

    public init(commit: String, protocolVersion: Int, webSourceHash: String) {
        self.commit = commit; self.protocolVersion = protocolVersion; self.webSourceHash = webSourceHash
    }
}

public struct DirectErrorResponse: Codable, Equatable, Sendable {
    public var errorCode: String
    /// Text for the user, in the language of the Mac; most refusals have only the code.
    public var message: String?
    public init(errorCode: String, message: String? = nil) { self.errorCode = errorCode; self.message = message }
}

// MARK: dangerous actions

/// Web actions that only a paired browser on the direct connection can run, each after its own confirmation.
public enum DirectDangerousAction: String, Codable, CaseIterable, Sendable {
    case addProject = "add_project"
    case deleteProject = "delete_project"
    case launchPlanStepFullAccess = "launch_plan_step_full_access"
    // The target of the actions below is a `DirectProjectActionTarget`.
    case widenProjectRole = "widen_project_role"
    case enableProjectAddOn = "enable_project_add_on"
    case addProjectFolder = "add_project_folder"
    case grantProjectFolderWrite = "grant_project_folder_write"
    case enableProjectAccessPreset = "enable_project_access_preset"
    case relocateProject = "relocate_project"
    /// An Overview card action meant for the Mac; the target is a `DirectOverviewCardActionTarget`.
    case runOverviewCardAction = "run_overview_card_action"
    /// Turns the coordinator's autonomy on; the target is `autonomyTarget`.
    case enableAutonomy = "enable_autonomy"
    /// Resets the open autonomy circuit breaker; the target is `autonomyTarget`.
    case clearAutonomyPause = "clear_autonomy_pause"
    /// Installs or updates the Watchdog; the target is `watchdogTarget`.
    case installWatchdog = "install_watchdog"
    /// A higher autonomy mode of a project; the target is a `DirectProjectActionTarget` with the mode in `value`.
    case raiseProjectAutonomyMode = "raise_project_autonomy_mode"
    /// Publishes changes that were installed but not published; the target is a `DirectConfirmManualLiveTarget`.
    case confirmManualLive = "confirm_manual_live"
    /// Applies an agent's settings request, also one that widens access; the target is a `DirectSettingsProposalTarget`.
    case applySettingsProposal = "apply_settings_proposal"
    /// Ends a verification train that nobody leads or owns; the target is a `DirectProjectActionTarget` with the train in `value`.
    case cancelOrphanTrain = "cancel_orphan_train"
    /// Starts a backlog item that the offline worker could not finish again with the standard role; the target is a
    /// `DirectProjectActionTarget` with the run in `value`.
    case runNeedsNetworkStandard = "run_needs_network_standard"
    /// A higher mode of the assistant; the target is a `DirectAssistantModeTarget`. `RemoteControl.setAssistantMode` lowers it.
    case setAssistantMode = "set_assistant_mode"
    /// Gives the backlog workers of a project the standard role with network again; the target is a `DirectProjectActionTarget` with `false` in `value`.
    case setOfflineBacklogWorker = "set_offline_backlog_worker"
    /// Lets autonomous work on a project reach its main branch again; the target is a `DirectProjectActionTarget` with `own` in `value`.
    /// `RemoteControl.setProjectDeliveryBoundary` narrows it.
    case setProjectDeliveryBoundary = "set_project_delivery_boundary"
    /// Lets the assistant work in a project; the target is a `DirectProjectActionTarget` with `true` in `value`.
    /// `RemoteControl.setAssistantProjectEnabled` takes the project away.
    case setAssistantProjectEnabled = "set_assistant_project_enabled"
    /// Takes back a published change of the assistant with a new commit; the target is a `DirectAssistantRedoTarget`.
    case assistantRedoDecision = "assistant_redo_decision"

    public static let autonomyTarget = "autonomy", watchdogTarget = "watchdog"
}

/// A target that travels as JSON text in `target`.
public protocol DirectActionTarget: Codable {}
extension DirectActionTarget {
    public init?(_ target: String) {
        guard let decoded = try? DirectRemoteProtocol.decoder().decode(Self.self, from: Data(target.utf8)) else { return nil }
        self = decoded
    }
    /// One text for one set of values: sorted keys, absent values left out.
    public var target: String {
        guard let data = try? DirectRemoteProtocol.encoder().encode(self) else { preconditionFailure("Text and flags always encode") }
        return String(decoding: data, as: UTF8.self)
    }
}

/// What a project settings action changes.
public struct DirectProjectActionTarget: DirectActionTarget, Equatable, Sendable {
    public var project: String
    /// The ID of a role, an add-on, an access set, a verification train or a backlog run, or the new value of a setting.
    public var value: String?
    /// A folder on the Mac.
    public var path: String?
    /// Whether agents may write to `path`.
    public var writable: Bool?

    public init(project: String, value: String? = nil, path: String? = nil, writable: Bool? = nil) {
        self.project = project; self.value = value; self.path = path; self.writable = writable
    }
}

/// One action of one Overview card, as the user saw it.
public struct DirectOverviewCardActionTarget: DirectActionTarget, Equatable, Sendable {
    public var projectID: String
    public var cardID: String
    public var actionID: String
    /// The digest of the card the user saw.
    public var digest: String
    /// The approved text, for an action with a text field.
    public var inputText: String?
    /// The chosen option, for an action with a choice.
    public var choiceID: String?
    /// The client showed the card's whole body.
    public var bodyVisible: Bool

    public init(projectID: String, cardID: String, actionID: String, digest: String, inputText: String? = nil, choiceID: String? = nil, bodyVisible: Bool) {
        self.projectID = projectID; self.cardID = cardID; self.actionID = actionID; self.digest = digest
        self.inputText = inputText; self.choiceID = choiceID; self.bodyVisible = bodyVisible
    }
}

/// The installed changes of the release pool that the user publishes.
public struct DirectConfirmManualLiveTarget: DirectActionTarget, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case installedUnpublished = "installed_unpublished"
    }
    public var kind: Kind
    /// Names exactly the branches and the build that the user saw; the Mac refuses any other.
    public var confirmDigest: String

    public init(kind: Kind, confirmDigest: String) { self.kind = kind; self.confirmDigest = confirmDigest }
}

/// One settings request of an agent, as the user saw it.
public struct DirectSettingsProposalTarget: DirectActionTarget, Equatable, Sendable {
    /// The chat that asked.
    public var chat: String
    /// The ID of its `RemoteApproval`.
    public var handle: String
    /// SHA-256 of the reviewed content, in hex.
    public var digest: String

    public init(chat: String, handle: String, digest: String) { self.chat = chat; self.handle = handle; self.digest = digest }
}

/// The mode that the assistant gets.
public struct DirectAssistantModeTarget: DirectActionTarget, Equatable, Sendable {
    /// `AssistantMode` raw value.
    public var mode: String
    /// The user turns `live` on before the recommended number of judged shadow decisions; it needs passed evals.
    public var earlyLive: Bool?

    public init(mode: String, earlyLive: Bool? = nil) { self.mode = mode; self.earlyLive = earlyLive }
}

/// The published decision of the assistant that the user takes back.
public struct DirectAssistantRedoTarget: DirectActionTarget, Equatable, Sendable {
    public var decisionID: String
    /// Names the decision and its commit as the user saw them; the Mac refuses any other.
    public var expectedDigest: String
    /// What to do differently.
    public var feedback: String

    public init(decisionID: String, expectedDigest: String, feedback: String) {
        self.decisionID = decisionID; self.expectedDigest = expectedDigest; self.feedback = feedback
    }
}

public struct DirectConfirmRequest: Codable, Equatable, Sendable {
    /// A `DirectDangerousAction`; a plain string, so an unknown action gets its own answer.
    public var action: String
    /// A folder path, a project ID, a plan ID, a fixed target of `DirectDangerousAction` or the JSON of a `DirectActionTarget`.
    public var target: String

    public init(action: String, target: String) { self.action = action; self.target = target }
}

/// What the user confirms, as the Mac sees it.
public struct DirectConfirmResponse: Codable, Equatable, Sendable {
    /// Works once, for this session, action and target, until `expiresAt`.
    public var token: String
    public var expiresAt: String
    public var action: String
    /// The canonical form; `DirectExecuteActionRequest` sends it back.
    public var target: String
    public var title: String
    public var effect: String
    public var details: [String]?

    public init(token: String, expiresAt: String, action: String, target: String, title: String, effect: String, details: [String]? = nil) {
        self.token = token; self.expiresAt = expiresAt; self.action = action; self.target = target
        self.title = title; self.effect = effect; self.details = details
    }
}

public struct DirectExecuteActionRequest: Codable, Equatable, Sendable {
    public var action: String
    public var target: String
    public var confirmationToken: String?

    public init(action: String, target: String, confirmationToken: String? = nil) {
        self.action = action; self.target = target; self.confirmationToken = confirmationToken
    }
}

public struct DirectExecuteActionResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var projectId: String?
    public var chatId: String?
    public var message: String?

    public init(ok: Bool, projectId: String? = nil, chatId: String? = nil, message: String? = nil) {
        self.ok = ok; self.projectId = projectId; self.chatId = chatId; self.message = message
    }
}

public struct DirectFolderEntry: Codable, Equatable, Sendable {
    public var name: String
    /// The real location when the entry is a link.
    public var path: String
    public var canSelect: Bool
    public var isAlreadyProject: Bool?

    public init(name: String, path: String, canSelect: Bool, isAlreadyProject: Bool? = nil) {
        self.name = name; self.path = path; self.canSelect = canSelect; self.isAlreadyProject = isAlreadyProject
    }
}

public struct DirectFolderListResponse: Codable, Equatable, Sendable {
    public var path: String
    /// Nil when the folder above cannot be listed.
    public var parentPath: String?
    public var homePath: String
    public var canSelectCurrent: Bool
    /// Text for the user: why this folder cannot be chosen.
    public var currentRefusalReason: String?
    public var entries: [DirectFolderEntry]

    public init(path: String, parentPath: String?, homePath: String, canSelectCurrent: Bool, currentRefusalReason: String?, entries: [DirectFolderEntry]) {
        self.path = path; self.parentPath = parentPath; self.homePath = homePath
        self.canSelectCurrent = canSelectCurrent; self.currentRefusalReason = currentRefusalReason; self.entries = entries
    }
}

/// A refusal of the folder list or of a dangerous action; the server sends it as a `DirectErrorResponse`.
public struct DirectActionError: Error, Equatable, Sendable {
    public var status: Int
    public var errorCode: String
    public var message: String

    public init(status: Int, errorCode: String, message: String) { self.status = status; self.errorCode = errorCode; self.message = message }
}

public struct DirectPairRequest: Codable, Equatable, Sendable {
    public var code: String
    public var kind: DirectClientKind
    public var deviceName: String

    public init(code: String, kind: DirectClientKind, deviceName: String) {
        self.code = code; self.kind = kind; self.deviceName = deviceName
    }
}

/// A browser gets `sessionId` and `originToken` (its other secret is the cookie), a bridge gets `bridgeId` and `bridgeAuthKey`.
public struct DirectPairResponse: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var sessionId: UUID?
    public var originToken: String?
    public var bridgeId: UUID?
    /// 32 random bytes in base64url. Sent only here; later requests prove the key with `DirectHMAC`.
    public var bridgeAuthKey: String?

    public init(environmentId: String, sessionId: UUID, originToken: String) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.sessionId = sessionId; self.originToken = originToken
    }
    public init(environmentId: String, bridgeId: UUID, bridgeAuthKey: String) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.bridgeId = bridgeId; self.bridgeAuthKey = bridgeAuthKey
    }
}

public struct DirectMintCodeResponse: Codable, Equatable, Sendable {
    public var pairCode: String
    public var expiresAt: Date
    public init(pairCode: String, expiresAt: Date) { self.pairCode = pairCode; self.expiresAt = expiresAt }
}

/// A paired browser or bridge, without its secrets.
public struct DirectSessionSummary: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: DirectClientKind
    public var deviceName: String
    public var createdAt: Date
    public var lastSeenAt: Date
    /// The session that asked.
    public var current: Bool

    public init(id: UUID, kind: DirectClientKind, deviceName: String, createdAt: Date, lastSeenAt: Date, current: Bool) {
        self.id = id; self.kind = kind; self.deviceName = deviceName
        self.createdAt = createdAt; self.lastSeenAt = lastSeenAt; self.current = current
    }
}

public struct DirectSessionsResponse: Codable, Equatable, Sendable {
    public var sessions: [DirectSessionSummary]
    public init(sessions: [DirectSessionSummary]) { self.sessions = sessions }
}

public struct DirectBootstrapResponse: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var webBuildId: String?
    /// The owner key of the browser's transcript cache.
    public var directOwner: String
    public var bridgeState: DirectBridgeState
    public var versionStatus: DirectVersionStatus?
    /// For browsers: the connected bridges, so an unlinked browser can choose one.
    public var bridges: [DirectBridgeSummary]?

    public init(environmentId: String, webBuildId: String?, bridgeState: DirectBridgeState, versionStatus: DirectVersionStatus? = nil,
                bridges: [DirectBridgeSummary]? = nil) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.webBuildId = webBuildId; directOwner = "direct:" + environmentId
        self.bridgeState = bridgeState; self.versionStatus = versionStatus; self.bridges = bridges
    }
}

/// The first frame of a browser on `/api/v1/events`; the server sends nothing before it.
public struct DirectEventsHello: Codable, Equatable, Sendable {
    public static let messageType = "hello"
    public var type: String
    public var originToken: String
    public init(originToken: String) { type = Self.messageType; self.originToken = originToken }
}

/// A server message on `/api/v1/events`.
public struct DirectEventsMessage: Codable, Equatable, Sendable {
    public static let helloAck = "hello_ack"
    /// A plain string: a newer server may send a type this client does not know, and the client ignores it.
    public var type: String
    public var environmentId: String
    public var protocolVersion: Int

    public init(type: String, environmentId: String) {
        self.type = type; self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
    }
}

/// A message in either direction on `/api/v1/events` after the sign-in. The payload has the fields of the Supabase broadcast of the same name.
public struct DirectEventsPacket: Codable, Equatable, Sendable {
    /// Server only: `entity` (`device`, `command` or `web`) and `device`, with `revision`, `id` and `status`, or `chat`.
    public static let changed = "changed"
    /// Live text and state of the watched chat, detail requests and their answers.
    public static let live = "live"
    public static let voice = "voice"
    /// Server only: `status` is `pending`, `restarting` or `none`.
    public static let restart = "restart"
    /// Server only, to browsers and bridges: `data` is a `DirectServersUpdatedPayload` in JSON.
    public static let serversUpdated = "servers.updated"
    /// Bridge only: `data` is a `DirectBridgeTunnelsPayload` in JSON.
    /// The server passes it on only to the browsers linked to that bridge.
    public static let bridgeTunnels = "bridge.tunnels"
    /// Server to bridge: `data` is a `DirectBridgeOpenCommand` in JSON.
    public static let bridgeOpen = "bridge.open"
    /// Bridge only: `data` is a `DirectBridgeOpenAck` in JSON.
    public static let bridgeOpenAck = "bridge.open.ack"
    /// A plain string: the other side ignores a type it does not know.
    public var type: String
    public var payload: [String: String]

    public init(type: String, payload: [String: String]) { self.type = type; self.payload = payload }
}

/// Why the Mac is about to become unreachable. The last `live` packet on both transports has `kind` = `host_status`.
public enum RemoteHostStopReason: String, Codable, CaseIterable, Sendable {
    /// The Mac goes to sleep.
    case sleep
    /// The user quits the app.
    case shutdown
    /// The user turned this remote access off.
    case disabled
    /// The app quits and starts again.
    case restarting

    public static let packetKind = "host_status"
    /// `at` is an ISO 8601 date.
    public func packet(device: String, at: String) -> [String: String] {
        ["kind": Self.packetKind, "device": device, "reason": rawValue, "at": at]
    }
}

// MARK: previews

/// Which addresses a dev server accepts connections on.
public enum DirectListeningAddressKind: String, Codable, CaseIterable, Sendable {
    case ipv4Loopback = "ipv4_loopback"
    case ipv6Loopback = "ipv6_loopback"
    case ipv4Any = "ipv4_any"
    /// `::`, which usually takes IPv4 connections too.
    case ipv6Any = "ipv6_any"
    /// One interface address; the tunnel dials loopback and does not reach it.
    case specific
}

public struct DirectDevServerPort: Codable, Equatable, Sendable {
    public var port: UInt16
    public var addressKind: DirectListeningAddressKind
    /// The bridge opens the port without a click.
    public var autoForward: Bool

    public init(port: UInt16, addressKind: DirectListeningAddressKind, autoForward: Bool) {
        self.port = port; self.addressKind = addressKind; self.autoForward = autoForward
    }
}

/// How the server knows the chat of a dev server.
public enum DirectDevServerConfidence: String, Codable, CaseIterable, Sendable {
    /// The process has the label of the chat.
    case env
    /// The process works in the chat's folder.
    case cwd
}

public struct DirectDevServer: Codable, Equatable, Sendable {
    public var chatId: String
    public var pid: Int32
    public var name: String
    public var ports: [DirectDevServerPort]
    public var confidence: DirectDevServerConfidence

    public init(chatId: String, pid: Int32, name: String, ports: [DirectDevServerPort], confidence: DirectDevServerConfidence) {
        self.chatId = chatId; self.pid = pid; self.name = name; self.ports = ports; self.confidence = confidence
    }
}

public struct DirectServersUpdatedPayload: Codable, Equatable, Sendable {
    public var servers: [DirectDevServer]
    public init(servers: [DirectDevServer]) { self.servers = servers }
}

public enum DirectBridgeMappingStatus: String, Codable, CaseIterable, Sendable {
    case exact, fallback
    case capQueued = "cap_queued"
    case error
}

/// Who holds the port on the MacBook.
public enum DirectConflictOwner: String, Codable, CaseIterable, Sendable {
    case sameUser = "same_user"
    case otherUser = "other_user"
}

public struct DirectBridgePortMapping: Codable, Equatable, Sendable {
    public var remotePort: UInt16
    public var localPort: UInt16
    public var status: DirectBridgeMappingStatus
    public var conflictOwner: DirectConflictOwner?
    public var conflictPid: Int32?
    public var conflictName: String?

    public init(remotePort: UInt16, localPort: UInt16, status: DirectBridgeMappingStatus,
                conflictOwner: DirectConflictOwner? = nil, conflictPid: Int32? = nil, conflictName: String? = nil) {
        self.remotePort = remotePort; self.localPort = localPort; self.status = status
        self.conflictOwner = conflictOwner; self.conflictPid = conflictPid; self.conflictName = conflictName
    }
}

public struct DirectBridgeTunnelsPayload: Codable, Equatable, Sendable {
    public var bridgeDeviceId: UUID
    public var deviceName: String
    public var mappings: [DirectBridgePortMapping]

    public init(bridgeDeviceId: UUID, deviceName: String, mappings: [DirectBridgePortMapping]) {
        self.bridgeDeviceId = bridgeDeviceId; self.deviceName = deviceName; self.mappings = mappings
    }
}

// MARK: bridge relay

public struct DirectBridgeSummary: Codable, Equatable, Sendable {
    public var id: UUID
    public var deviceName: String
    /// Whether it serves the browser that asks.
    public var isLinked: Bool
    public init(id: UUID, deviceName: String, isLinked: Bool) { self.id = id; self.deviceName = deviceName; self.isLinked = isLinked }
}

public struct DirectBridgeLinkRequest: Codable, Equatable, Sendable {
    public var bridgeDeviceId: UUID
    public init(bridgeDeviceId: UUID) { self.bridgeDeviceId = bridgeDeviceId }
}

public struct DirectBridgeLinkResponse: Codable, Equatable, Sendable {
    public var bridgeDeviceId: UUID
    public var deviceName: String
    public var bridgeState: DirectBridgeState
    public init(bridgeDeviceId: UUID, deviceName: String, bridgeState: DirectBridgeState) {
        self.bridgeDeviceId = bridgeDeviceId; self.deviceName = deviceName; self.bridgeState = bridgeState
    }
}

public enum DirectBridgeOpenKind: String, Codable, CaseIterable, Sendable { case preview, terminal, editor }
public enum DirectRemoteEditor: String, Codable, CaseIterable, Sendable { case vscode, cursor, zed }

/// What a browser asks its bridge to open.
public struct DirectBridgeOpenRequest: Codable, Equatable, Sendable {
    public var bridgeDeviceId: UUID
    public var kind: DirectBridgeOpenKind
    /// Required for a terminal and an editor.
    public var chatId: String?
    /// Required for a preview.
    public var port: UInt16?
    /// For an editor: a file or folder of the chat, absolute or relative to its folder. For a preview: the path of the page.
    public var path: String?
    public var line: Int?
    public var col: Int?
    /// Required for an editor.
    public var editor: DirectRemoteEditor?
    /// Terminal only: text for the prompt. It runs only when the user presses Return.
    public var command: String?

    public init(bridgeDeviceId: UUID, kind: DirectBridgeOpenKind, chatId: String? = nil, port: UInt16? = nil, path: String? = nil,
                line: Int? = nil, col: Int? = nil, editor: DirectRemoteEditor? = nil, command: String? = nil) {
        self.bridgeDeviceId = bridgeDeviceId; self.kind = kind; self.chatId = chatId; self.port = port; self.path = path
        self.line = line; self.col = col; self.editor = editor; self.command = command
    }
}

/// How the MacBook reaches the Mac Studio over SSH.
public struct DirectSSHTarget: Codable, Equatable, Sendable {
    public var host: String
    public var user: String
    /// A line of `ssh_host_ed25519_key.pub`.
    public var hostPublicKey: String?
    public init(host: String, user: String, hostPublicKey: String?) { self.host = host; self.user = user; self.hostPublicKey = hostPublicKey }
}

/// A checked request, on its way to the bridge.
public struct DirectBridgeOpenCommand: Codable, Equatable, Sendable {
    public var requestId: UUID
    public var kind: DirectBridgeOpenKind
    public var port: UInt16?
    /// For an editor and a terminal: a real absolute path on the Mac Studio. For a preview: the path of the page.
    public var path: String?
    public var line: Int?
    public var col: Int?
    public var editor: DirectRemoteEditor?
    /// For a terminal and an editor.
    public var ssh: DirectSSHTarget?
    /// Terminal only: text for the prompt, not to be run.
    public var command: String?

    public init(requestId: UUID = UUID(), kind: DirectBridgeOpenKind, port: UInt16? = nil, path: String? = nil, line: Int? = nil, col: Int? = nil,
                editor: DirectRemoteEditor? = nil, ssh: DirectSSHTarget? = nil, command: String? = nil) {
        self.requestId = requestId; self.kind = kind; self.port = port; self.path = path
        self.line = line; self.col = col; self.editor = editor; self.ssh = ssh; self.command = command
    }
}

public enum DirectBridgeOpenStatus: String, Codable, CaseIterable, Sendable {
    case opened
    case appNotFound = "app_not_found"
    case sshFailed = "ssh_failed"
    /// The user must confirm the port in the bridge.
    case approvalRequired = "approval_required"
    case denied
    /// Set by the server: the bridge did not answer in time.
    case timeout
}

public enum DirectSSHPreflightStatus: String, Codable, CaseIterable, Error, Sendable {
    case ok
    case connectionRefused = "ssh_connection_refused"
    case hostKeyUnknown = "ssh_host_key_unknown"
    case authFailed = "ssh_auth_failed"
    case timeout = "ssh_timeout"
    case error = "ssh_error"
}

/// The bridge's answer to a `DirectBridgeOpenCommand`, and the body of the browser's answer.
public struct DirectBridgeOpenAck: Codable, Equatable, Sendable {
    public var requestId: UUID
    public var status: DirectBridgeOpenStatus
    /// The reason of `ssh_failed`.
    public var sshStatus: DirectSSHPreflightStatus?
    /// The terminal got the command. Missing from a bridge that is too old to know commands.
    public var hasCommand: Bool?
    public init(requestId: UUID, status: DirectBridgeOpenStatus, sshStatus: DirectSSHPreflightStatus? = nil, hasCommand: Bool? = nil) {
        self.requestId = requestId; self.status = status; self.sshStatus = sshStatus; self.hasCommand = hasCommand
    }
}

public struct DirectBridgeTerminalTarget: Codable, Equatable, Sendable {
    public var ssh: DirectSSHTarget
    public var cwd: String
    /// Text for the prompt, not to be run.
    public var command: String?
    public init(ssh: DirectSSHTarget, cwd: String, command: String? = nil) { self.ssh = ssh; self.cwd = cwd; self.command = command }
}

public enum DirectPreviewPortStatus: String, Codable, CaseIterable, Sendable {
    case ready
    /// No agent started this server: the user of the bridge must confirm the port.
    case approvalRequired = "approval_required"
    /// Never forwarded, also after a confirmation.
    case denied = "port_denied"
}

public struct DirectPreviewEnsureRequest: Codable, Equatable, Sendable {
    public var port: UInt16
    public init(port: UInt16) { self.port = port }
}

public struct DirectPreviewEnsureResponse: Codable, Equatable, Sendable {
    public var port: UInt16
    public var status: DirectPreviewPortStatus
    public init(port: UInt16, status: DirectPreviewPortStatus) { self.port = port; self.status = status }
}

public struct DirectPreviewApprovePortRequest: Codable, Equatable, Sendable {
    public var port: UInt16
    public init(port: UInt16) { self.port = port }
}

/// `ready` or `port_denied`.
public struct DirectPreviewApprovePortResponse: Codable, Equatable, Sendable {
    public var port: UInt16
    public var status: DirectPreviewPortStatus
    public init(port: UInt16, status: DirectPreviewPortStatus) { self.port = port; self.status = status }
}

/// Both fields as in `DirectDevServer`.
public struct DirectStopDevServerRequest: Codable, Equatable, Sendable {
    public var chatId: String
    public var pid: Int32
    public init(chatId: String, pid: Int32) { self.chatId = chatId; self.pid = pid }
}

/// Why the server did not open a preview tunnel.
public enum DirectTunnelRefusal: String, Codable, CaseIterable, Error, Sendable {
    /// Nothing listens on the port.
    case portRefused = "port_refused"
    case portDenied = "port_denied"
    case approvalRequired = "approval_required"
    /// Too many open streams of this bridge.
    case tunnelLimit = "tunnel_limit"

    public var status: Int { self == .tunnelLimit ? 429 : 404 }
}

/// Finishes an upload whose chunks the server has. `filename` may instead have been sent as the chunk `name`.
public struct DirectAttachmentCommit: Codable, Equatable, Sendable {
    public var filename: String?
    public var mediaType: String
    public var byteCount: Int
    public var sha256: String

    public init(filename: String? = nil, mediaType: String, byteCount: Int, sha256: String) {
        self.filename = filename; self.mediaType = mediaType; self.byteCount = byteCount; self.sha256 = sha256
    }
}

public struct DirectAttachmentToken: Codable, Equatable, Sendable {
    /// A path with a query on the same origin.
    public var url: String
    public var expiresAt: Date
    public init(url: String, expiresAt: Date) { self.url = url; self.expiresAt = expiresAt }
}

// MARK: files

public enum DirectFileKind: String, Codable, CaseIterable, Sendable { case file, directory }

/// A file or folder of a chat. A link has the kind and size of its target.
public struct DirectFileEntry: Codable, Equatable, Sendable {
    public var name: String
    /// Relative to the folder of the chat.
    public var path: String
    public var kind: DirectFileKind
    /// Only for a file.
    public var size: Int?
    public var modifiedAt: Date

    public init(name: String, path: String, kind: DirectFileKind, size: Int?, modifiedAt: Date) {
        self.name = name; self.path = path; self.kind = kind; self.size = size; self.modifiedAt = modifiedAt
    }
}

/// The answer of `GET /api/v1/chats/:id/files`: folders first. Entries the server does not open are left out.
public struct DirectFileListResponse: Codable, Equatable, Sendable {
    /// Relative to the folder of the chat; empty for that folder.
    public var path: String
    public var entries: [DirectFileEntry]
    public var truncated: Bool

    public init(path: String, entries: [DirectFileEntry], truncated: Bool) { self.path = path; self.entries = entries; self.truncated = truncated }
}

/// The answer of `GET /api/v1/chats/:id/file`.
public struct DirectFileContentResponse: Codable, Equatable, Sendable {
    public var path: String
    /// Of the whole file.
    public var size: Int
    public var mediaType: String
    public var isBinary: Bool
    /// `content` is only the start of the file.
    public var truncated: Bool
    /// Nil for a binary file.
    public var content: String?

    public init(path: String, size: Int, mediaType: String, isBinary: Bool, truncated: Bool, content: String?) {
        self.path = path; self.size = size; self.mediaType = mediaType
        self.isBinary = isBinary; self.truncated = truncated; self.content = content
    }
}

public enum DirectDiffFileStatus: String, Codable, CaseIterable, Sendable {
    case added, modified, deleted, unmerged, untracked
    case typeChanged = "type_changed"
}

public struct DirectDiffFileSummary: Codable, Equatable, Sendable {
    /// Relative to the folder of the chat.
    public var path: String
    public var status: DirectDiffFileStatus
    /// Nil for a binary, untracked or omitted file.
    public var added: Int?
    public var removed: Int?
    public var isBinary: Bool
    /// The error code of the file, such as `secret_file`, when its changes are not in the patch.
    public var omitted: String?

    public init(path: String, status: DirectDiffFileStatus, added: Int? = nil, removed: Int? = nil, isBinary: Bool = false, omitted: String? = nil) {
        self.path = path; self.status = status; self.added = added; self.removed = removed; self.isBinary = isBinary; self.omitted = omitted
    }
}

/// The answer of `GET /api/v1/chats/:id/diff`: the working tree against the last commit.
public struct DirectDiffResponse: Codable, Equatable, Sendable {
    public var files: [DirectDiffFileSummary]
    /// A unified diff without untracked and omitted files.
    public var patch: String
    /// The list or the patch reached its limit.
    public var truncated: Bool

    public init(files: [DirectDiffFileSummary], patch: String, truncated: Bool) { self.files = files; self.patch = patch; self.truncated = truncated }
}

public struct DirectMediaTokenResponse: Codable, Equatable, Sendable {
    /// A path with a query on the same origin.
    public var url: String
    public var expiresAt: Date
    public init(url: String, expiresAt: Date) { self.url = url; self.expiresAt = expiresAt }
}

// MARK: signatures

/// The mutual proof between a bridge and the server. Both ends sign fields joined with `|`; the raw key never travels after pairing.
/// Timestamps are Unix seconds in decimal, `hostOrigin` is `https://host[:port]` without the default port, signatures are lowercase hex.
public enum DirectHMAC {
    public static func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    public static func requestSignature(key: Data, method: String, pathAndQuery: String, hostOrigin: String,
                                        timestamp: String, nonce: String, body: Data) -> String {
        sign([method, pathAndQuery, hostOrigin, timestamp, nonce, sha256Hex(body)], key: key)
    }
    public static func verifyRequest(_ signature: String, key: Data, method: String, pathAndQuery: String, hostOrigin: String,
                                     timestamp: String, nonce: String, body: Data) -> Bool {
        verify(signature, [method, pathAndQuery, hostOrigin, timestamp, nonce, sha256Hex(body)], key: key)
    }

    public static func upgradeSignature(key: Data, pathAndQuery: String, hostOrigin: String, timestamp: String, webSocketKey: String) -> String {
        sign(["ws", pathAndQuery, hostOrigin, timestamp, webSocketKey], key: key)
    }
    public static func verifyUpgrade(_ signature: String, key: Data, pathAndQuery: String, hostOrigin: String,
                                     timestamp: String, webSocketKey: String) -> Bool {
        verify(signature, ["ws", pathAndQuery, hostOrigin, timestamp, webSocketKey], key: key)
    }

    /// The server's answer to one request. For a WebSocket upgrade `nonce` is the `Sec-WebSocket-Key` and `status` is 101.
    public static func serverSignature(key: Data, nonce: String, status: Int, environmentId: String) -> String {
        sign(["server", nonce, String(status), environmentId], key: key)
    }
    public static func verifyServer(_ signature: String, key: Data, nonce: String, status: Int, environmentId: String) -> Bool {
        verify(signature, ["server", nonce, String(status), environmentId], key: key)
    }

    private static func sign(_ fields: [String], key: Data) -> String {
        hex(HMAC<SHA256>.authenticationCode(for: Data(fields.joined(separator: "|").utf8), using: SymmetricKey(data: key)))
    }
    /// A field with the separator could stand for two other fields, so it never verifies.
    private static func verify(_ signature: String, _ fields: [String], key: Data) -> Bool {
        guard !fields.contains(where: { $0.contains("|") }), let code = bytes(hex: signature) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(fields.joined(separator: "|").utf8), using: SymmetricKey(data: key))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    private static func bytes(hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count == SHA256.byteCount * 2 else { return nil }
        var result = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else { return nil }
            result.append(high << 4 | low)
        }
        return result
    }
    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        default: nil
        }
    }
}
