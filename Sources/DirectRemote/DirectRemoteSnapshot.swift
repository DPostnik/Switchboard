import AppCore
import Foundation
import SwitchboardShared

/// A folder outside the project that its agents may use.
public struct DirectProjectExtraRoot: Codable, Equatable, Sendable {
    public var path: String
    public var writable: Bool
    public init(path: String, writable: Bool) { self.path = path; self.writable = writable }
}

public struct DirectProjectMeta: Codable, Equatable, Sendable {
    public var projectRoot: String
    public var extraRoots: [DirectProjectExtraRoot]
    public init(projectRoot: String, extraRoots: [DirectProjectExtraRoot] = []) { self.projectRoot = projectRoot; self.extraRoots = extraRoots }
}

public struct DirectChatMeta: Codable, Equatable, Sendable {
    public var cwd: String
    public init(cwd: String) { self.cwd = cwd }
}

/// The answer of `GET /api/v1/snapshot`. Host paths and SSH data stay in this wrapper: `RemoteSnapshot` also goes to the cloud.
public struct DirectRemoteEnvelope: Codable, Sendable {
    public var device: RemoteDevice
    public var sshHost: String?
    public var sshUser: String?
    public var sshHostPublicKey: String?
    /// By project ID.
    public var projects: [String: DirectProjectMeta]
    /// By chat ID.
    public var chats: [String: DirectChatMeta]

    public init(device: RemoteDevice, sshHost: String?, sshUser: String?, sshHostPublicKey: String?,
                projects: [String: DirectProjectMeta], chats: [String: DirectChatMeta]) {
        self.device = device; self.sshHost = sshHost; self.sshUser = sshUser; self.sshHostPublicKey = sshHostPublicKey
        self.projects = projects; self.chats = chats
    }
}

/// The answer of `GET /api/v1/changes`, the sending side of `RemoteSnapshotDelta`.
public struct DirectSnapshotDelta: Encodable, Sendable {
    /// Its snapshot has no chats.
    public var device: RemoteDevice
    public var chats: [RemoteChat]
    /// Every chat of the snapshot, in order.
    public var order: [String]
    /// By project ID, every shared project; nil when the client already has them.
    public var projects: [String: DirectProjectMeta]?
}

/// The current snapshot and project folders, with the revision of the last change of each chat and of the folders.
public struct DirectSnapshotHistory: Sendable {
    public private(set) var snapshot: RemoteSnapshot?
    public private(set) var projects: [String: DirectProjectMeta]?
    public private(set) var revision: Int64
    private var projectsRevision: Int64 = 0
    private var chatRevisions: [String: Int64] = [:]

    /// Revisions start at the current time in milliseconds, so they keep growing when the app restarts.
    public init(start: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) { revision = start }

    /// False when nothing changed.
    public mutating func record(_ next: RemoteSnapshot, projects nextProjects: [String: DirectProjectMeta] = [:]) -> Bool {
        guard next != snapshot || nextProjects != projects else { return false }
        let old = Dictionary((snapshot?.chats ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        revision += 1
        var revisions: [String: Int64] = [:]
        for chat in next.chats { revisions[chat.id] = old[chat.id] == chat ? chatRevisions[chat.id] : revision }
        chatRevisions = revisions
        snapshot = next
        if nextProjects != projects { projects = nextProjects; projectsRevision = revision }
        return true
    }

    /// What a client with revision `since` misses; every chat when it comes from an earlier run of the app.
    /// Nil when it has the latest revision, or one this server never gave: then it needs the full snapshot.
    public func delta(since: Int64, device id: String, owner: String) -> DirectSnapshotDelta? {
        guard let snapshot, since < revision else { return nil }
        var device = RemoteDevice(id: id, owner: owner, snapshot: RemoteSnapshot(projects: snapshot.projects, chats: [], remoteCapabilities: snapshot.remoteCapabilities))
        device.revision = revision
        return DirectSnapshotDelta(device: device, chats: snapshot.chats.filter { (chatRevisions[$0.id] ?? revision) > since }, order: snapshot.chats.map(\.id),
                                   projects: projectsRevision > since ? projects : nil)
    }
}

/// `?mode=index` of a chat's messages.
public struct DirectMessageStub: Codable, Equatable, Sendable {
    public var id: String
    public var updated: String?
    public init(id: String, updated: String?) { self.id = id; self.updated = updated }
}

/// `?mode=probe` of a chat's messages.
public struct DirectMessagesProbe: Codable, Equatable, Sendable {
    public var count: Int
    public var maxUpdated: String?
    public init(count: Int, maxUpdated: String?) { self.count = count; self.maxUpdated = maxUpdated }
}

// MARK: dev servers

extension DirectDevServer {
    /// One entry for each chat and process.
    public static func list(_ tracker: AgentServersStabilityTracker) -> [DirectDevServer] {
        var servers: [DirectDevServer] = []
        for entry in tracker.entries {
            let source = entry.source, endpoint = entry.endpoint
            // The bridge must not open a port by itself that the tunnel refuses or cannot reach.
            let autoForward = entry.isStable && endpoint.addressKind != .specific && !PreviewTunnelHandler.isDeniedNumber(endpoint.port)
            let port = DirectDevServerPort(port: endpoint.port, addressKind: endpoint.addressKind, autoForward: autoForward)
            if let index = servers.firstIndex(where: { $0.chatId == source.chat && $0.pid == source.server.record.pid }) {
                servers[index].ports.append(port)
            } else {
                servers.append(DirectDevServer(chatId: source.chat, pid: source.server.record.pid, name: source.server.name, ports: [port],
                                               confidence: source.isLabelled ? .env : .cwd))
            }
        }
        return servers
    }
}

// MARK: backend

public enum DirectCommandReceipt: Sendable {
    /// Stored; it runs after the answer, and a `changed` event reports the result.
    case accepted(RemoteCommand)
    case duplicate
    case invalid
}

/// One open `/api/v1/events` connection of a browser: a tab.
public struct DirectEventsPeer: Hashable, Sendable {
    public let session: UUID
    public let connection: UUID
    public init(session: UUID, connection: UUID) { self.session = session; self.connection = connection }
}

/// The app behind the server. Every call comes from a client whose credentials the server has checked.
public protocol DirectRemoteBackend: Sendable {
    func snapshot() async -> DirectRemoteEnvelope?
    func changes(since: Int64) async -> DirectSnapshotDelta?
    /// The latest commands, newest first.
    func commands() async -> [RemoteCommand]
    func command(_ id: String) async -> RemoteCommand?
    func submit(_ command: RemoteCommand) async throws -> DirectCommandReceipt
    /// Nil for a chat that is not shared.
    func messages(chat: String) async -> [RemoteWebMessage]?
    /// Chat ID -> ISO date of its last activity.
    func activity() async -> [String: String]
    /// The archived original of an image or video in this chat.
    func original(chat: String, image: String) async -> URL?
    func connected(_ peer: DirectEventsPeer) async
    func disconnected(_ peer: DirectEventsPeer) async
    /// Packets of one peer arrive in order; the next one waits until this returns.
    func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) async
    /// An `/api/v1/events` connection of a bridge.
    func bridgeConnected(_ connection: UUID) async
    func bridgeDisconnected(_ connection: UUID) async
    /// Servers the agents of shared chats started. `refresh` looks for new ones first.
    func devServers(refresh: Bool) async -> [DirectDevServer]
    /// False when this chat has no such server.
    func stopDevServer(chat: String, pid: Int32) async -> Bool
    /// The folder a shared chat works in; nil for any other chat.
    func chatRoot(chat: String) async -> String?
    /// The app's own folder with the video guides of the assistant.
    func assistantVideoGuidesRoot() async -> String?
    /// Nil until this Mac knows its own name.
    func sshTarget() async -> DirectSSHTarget?
    /// The folders inside `path`, or inside the home folder. Never files. `allowExistingProjects` also offers the folders of projects.
    func listFolders(path: String?, allowExistingProjects: Bool) async -> Result<DirectFolderListResponse, DirectActionError>
    /// Describes the action and gives a one-time token bound to this Web session.
    func confirmDangerousAction(_ request: DirectConfirmRequest, sessionID: UUID) async -> Result<DirectConfirmResponse, DirectActionError>
    func executeDangerousAction(_ request: DirectExecuteActionRequest, sessionID: UUID) async -> Result<DirectExecuteActionResponse, DirectActionError>
}

/// A backend without dev servers, where every preview port needs a confirmation, and without folders to open.
extension DirectRemoteBackend {
    public func bridgeConnected(_ connection: UUID) async {}
    public func bridgeDisconnected(_ connection: UUID) async {}
    public func devServers(refresh: Bool) async -> [DirectDevServer] { [] }
    public func stopDevServer(chat: String, pid: Int32) async -> Bool { false }
    public func chatRoot(chat: String) async -> String? { nil }
    public func assistantVideoGuidesRoot() async -> String? { nil }
    public func sshTarget() async -> DirectSSHTarget? { nil }
    public func listFolders(path: String?, allowExistingProjects: Bool = false) async -> Result<DirectFolderListResponse, DirectActionError> {
        .failure(.unavailable)
    }
    public func confirmDangerousAction(_ request: DirectConfirmRequest, sessionID: UUID) async -> Result<DirectConfirmResponse, DirectActionError> {
        .failure(.unavailable)
    }
    public func executeDangerousAction(_ request: DirectExecuteActionRequest, sessionID: UUID) async -> Result<DirectExecuteActionResponse, DirectActionError> {
        .failure(.unavailable)
    }
}

extension DirectActionError {
    /// The app is still starting or already closing.
    public static var unavailable: Self {
        Self(status: 503, errorCode: "unavailable", message: L10n.text("Switchboard на Mac пока недоступен. Повтори позже.", "Switchboard on the Mac is not available yet. Try again later."))
    }
}
