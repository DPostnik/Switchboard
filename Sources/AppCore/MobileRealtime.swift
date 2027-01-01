import Foundation
import Network

public struct RemoteSnapshotPatch: Encodable, Sendable {
    public let device_id: String
    public let device_name: String
    /// Nil keeps the list the cloud already has.
    public let project_list: [RemoteProject]?
    public let chat_order: [String]
    public let changed_chats: [RemoteChat]
    private enum CodingKeys: String, CodingKey { case device_id, device_name, project_list, chat_order, changed_chats }
    /// Both snapshots are complete; the patch carries and compares their `sharingCatalogs` copies, so a changed model or role
    /// list does not send every chat again.
    /// `keepsProjects` leaves out a list equal to `previous`; only a schema with `remote_overview_version` accepts that.
    public init(device: RemoteDevice, previous: RemoteSnapshot?, keepsProjects: Bool = false) {
        device_id = device.id; device_name = device.name
        let snapshot = device.snapshot.sharingCatalogs(), previous = previous?.sharingCatalogs()
        project_list = keepsProjects && previous?.projects == snapshot.projects ? nil : snapshot.projects
        chat_order = snapshot.chats.map(\.id)
        changed_chats = snapshot.chats.filter { chat in
            previous?.chats.first(where: { $0.id == chat.id }) != chat
        }
    }
    /// PostgREST finds the function by its argument names, so a kept list is an explicit null, not a missing key.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(device_id, forKey: .device_id)
        try container.encode(device_name, forKey: .device_name)
        try container.encode(project_list, forKey: .project_list)
        try container.encode(chat_order, forKey: .chat_order)
        try container.encode(changed_chats, forKey: .changed_chats)
    }
}

public struct RemoteSnapshotDelta: Decodable, Sendable {
    public var device: RemoteDevice
    public var chats: [RemoteChat]
    public var order: [String]
    public func applying(to previous: RemoteDevice?) -> RemoteDevice {
        guard (device.revision ?? 0) >= (previous?.revision ?? -1) else { return previous! }
        var result = device
        let available = Dictionary((previous?.snapshot.chats ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            .merging(Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b }), uniquingKeysWith: { _, b in b })
        result.snapshot.chats = order.compactMap { available[$0] }
        return result
    }
}

public enum RemoteConnectionState: Equatable, Sendable {
    case stopped, connecting, subscribing, syncing, connected, offline, retrying, authenticationRequired, failed
    public var text: String {
        switch self {
        case .stopped: L10n.text("Соединение приостановлено", "Connection paused")
        case .connecting: L10n.text("Подключаемся к серверу…", "Connecting to server…")
        case .subscribing: L10n.text("Подписываемся на события…", "Subscribing to events…")
        case .syncing: L10n.text("Обновляем данные…", "Synchronizing…")
        case .connected: L10n.text("Сервер на связи", "Server connected")
        case .offline: L10n.text("Нет сети. Подключимся после её восстановления.", "Offline. Will reconnect when the network returns.")
        case .retrying: L10n.text("Восстанавливаем соединение…", "Reconnecting…")
        case .authenticationRequired: L10n.text("Войди в Supabase заново.", "Sign in to Supabase again.")
        case .failed: L10n.text("Соединение недоступно. Проверь настройки.", "Connection unavailable. Check settings.")
        }
    }
}

public struct RemoteRealtimeCredentials: Sendable {
    public let url: URL
    public let owner: String
    public let token: String
    public init(url: URL, owner: String, token: String) { self.url = url; self.owner = owner; self.token = token }
}

public struct RemoteInvalidation: Sendable, Equatable {
    public let entity: String
    public let device: String
    public let command: String?
    public let status: String?
    /// The chat whose full messages changed, for entity `web`.
    public var chat: String? = nil
}

/// An app restart the Mac announces in its Presence, so a phone can tell it from a lost connection.
public enum RemoteRestart: String, Sendable {
    /// Requested; the app waits until every chat is idle.
    case pending
    /// The app closes next and comes back by itself.
    case restarting
}

/// Only identifiers and role are retained; Presence is advisory, never command authorization.
public struct RemotePresence: Equatable, Sendable {
    public var macs: Set<String> = []
    public var phones: Set<String> = []
    /// The phones that take streamed text from live packets (`RemoteLiveReply`); the others read it from the cloud.
    public var livePhones: Set<String> = []
}

@MainActor public protocol RemoteSocket: AnyObject {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

@MainActor private final class NativeRemoteSocket: RemoteSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 256 * 1024
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data: throw RemoteFailure.realtimeProtocol // Pinned JSON protocol 1.0.0.
        @unknown default: throw RemoteFailure.realtimeProtocol
        }
    }
    func close() { task.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
}

/// A close always ends pending sends and receives. URLSessionWebSocketTask can leave a
/// receive pending after cancellation, which would stop the reconnect loop for good.
@MainActor final class ClosingRemoteSocket: RemoteSocket {
    private let base: any RemoteSocket
    private var closed = false
    private var waiters: [UUID: CheckedContinuation<String, Error>] = [:]
    init(_ base: any RemoteSocket) { self.base = base }
    func send(_ text: String) async throws { _ = try await finishing { try await $0.send(text); return "" } }
    func receive() async throws -> String { try await finishing { try await $0.receive() } }
    func close() {
        closed = true; base.close()
        let pending = waiters; waiters = [:]
        for waiter in pending.values { waiter.resume(throwing: URLError(.cancelled)) }
    }
    private func finishing(_ operation: @escaping @MainActor (any RemoteSocket) async throws -> String) async throws -> String {
        guard !closed else { throw URLError(.cancelled) }
        let id = UUID(), base = base
        return try await withCheckedThrowingContinuation { continuation in
            waiters[id] = continuation
            Task { @MainActor [weak self] in
                // Closed before this task started: the waiter was already failed; never touch the closed socket.
                guard let self, waiters[id] != nil else { return }
                let result: Result<String, Error>
                do { result = .success(try await operation(base)) } catch { result = .failure(error) }
                waiters.removeValue(forKey: id)?.resume(with: result)
            }
        }
    }
}

/// Coalesces work caused by events, including events received during an await.
/// No timer exists when clean. Cancellation/generation guards prevent stale workers
/// from clearing or applying work belonging to a newer connection.
/// Requests made while a delay is pending are merged into that run; a request with a
/// shorter delay cuts the pending wait short, so an immediate request never waits.
@MainActor public final class RemoteEventWork {
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var dirty = false
    /// Delay before the next run, nil when none is pending.
    private var pendingDelay: Duration?
    private var timer: Task<Void, Error>?
    /// A run waits, is in progress, or was requested again during one.
    public var hasPendingWork: Bool { dirty || task != nil }
    public init() {}
    public func cancel() {
        generation = UUID(); task?.cancel(); task = nil; timer?.cancel(); timer = nil; dirty = false; pendingDelay = nil
    }
    public func enqueue(delay: Duration = .zero, operation: @escaping @MainActor () async throws -> Void,
                        failure: @escaping @MainActor (Error) -> Void) {
        dirty = true
        if let pending = pendingDelay {
            if delay < pending { pendingDelay = delay; timer?.cancel() }
        } else { pendingDelay = delay }
        guard task == nil else { return }
        let ticket = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == ticket { task = nil; pendingDelay = nil } }
            do {
                while dirty, generation == ticket {
                    try await wait(ticket)
                    try Task.checkCancellation()
                    dirty = false
                    try await operation()
                }
            } catch {
                guard generation == ticket, !Task.isCancelled else { return }
                failure(error)
            }
        }
    }
    private func wait(_ ticket: UUID) async throws {
        while generation == ticket, let delay = pendingDelay, delay > .zero {
            let sleep = Task { try await Task.sleep(for: delay) }
            timer = sleep
            do { try await sleep.value; break } catch { try Task.checkCancellation() }
            // The timer was cut short by a sooner request: wait out the shorter delay, if any.
        }
        if generation == ticket { pendingDelay = nil; timer = nil }
    }
}

/// Why the channel closed. Raw values go to the log, so they never carry private data.
public enum RemoteDisconnectReason: String, Sendable {
    case channelError = "phx_error", channelClosed = "phx_close", systemError = "system_error"
    case heartbeatTimeout = "heartbeat_timeout", subscribeTimeout = "subscribe_timeout"
    case socketError = "socket_error", networkChanged = "network_changed"
    /// A read or publish over HTTP failed, so the channel reconnects and reconciles.
    case syncFailed = "sync_failed"
    case sleep, stop, authRequired = "auth_required"
}

/// Diagnostics of the channel for the app's log; no tokens, addresses, names or text.
public enum RemoteRealtimeEvent: Equatable, Sendable {
    /// `attempt` counts from 1 and starts over after a stable connection.
    case connected(attempt: Int)
    case disconnected(reason: RemoteDisconnectReason)
    /// The heartbeat timer fired late: the process was throttled or suspended.
    case lateHeartbeat(expectedSeconds: Double, actualSeconds: Double)
    case networkChanged(available: Bool, routeChanged: Bool)
}

/// Phoenix/Supabase JSON v1.0.0. Socket lifecycle owns no command submission.
@MainActor public final class RemoteRealtime {
    public private(set) var state: RemoteConnectionState = .stopped
    public private(set) var presence = RemotePresence()
    public private(set) var receivedBytes = 0
    public private(set) var sentBytes = 0
    public var onState: (RemoteConnectionState) -> Void = { _ in }
    public var onPresence: (RemotePresence) -> Void = { _ in }
    public var onChange: (RemoteInvalidation) -> Void = { _ in }
    public var onError: (Error) -> Void = { _ in }
    public var onEvent: (RemoteRealtimeEvent) -> Void = { _ in }
    public var onVoice: (([String: String]) -> Void)?
    /// Live packets of the owner's other devices: a phone names the chat it shows.
    public var onLive: (([String: String]) -> Void)?
    /// The owner's private channel for packets that are not stored: dictation and live text.
    private var voiceChannel: (topic: String, join: String)?
    public var canSendPackets: Bool { state == .connected && voiceChannel != nil }
    /// Part of this client's Presence; a reconnect announces the current value again.
    public var restart: RemoteRestart? {
        didSet {
            guard restart != oldValue, let socket, let presenceChannel else { return }
            // A failed send also ends the receive loop, and the next connection tracks the current value.
            Task { try? await track(socket, topic: presenceChannel.topic, join: presenceChannel.join) }
        }
    }
    /// Set once this connection tracks its Presence.
    private var presenceChannel: (topic: String, join: String)?
    private func track(_ connection: any RemoteSocket, topic: String, join: String) async throws {
        var meta = ["role": role, "device": device]
        if let restart { meta["restart"] = restart.rawValue }
        _ = try await send(connection, topic: topic, event: "presence", payload: [
            "type": "presence", "event": "track", "payload": meta
        ], join: join)
    }
    public func sendVoice(_ packet: [String: String]) async throws { try await broadcast("voice", packet) }
    public func sendLive(_ packet: [String: String]) async throws { try await broadcast("live", packet) }
    private func broadcast(_ event: String, _ packet: [String: String]) async throws {
        guard state == .connected, let socket, let voiceChannel else { throw RemoteFailure.realtimeSetup }
        _ = try await send(socket, topic: voiceChannel.topic, event: "broadcast", payload: [
            "type": "broadcast", "event": event, "payload": packet
        ], join: voiceChannel.join)
    }
    private let credentials: @MainActor () async throws -> RemoteRealtimeCredentials
    private let ready: @MainActor () async throws -> Void
    private let factory: @MainActor (URL) -> any RemoteSocket
    private let role: String
    private let device: String
    private var worker: Task<Void, Never>?
    private var retrySleep: Task<Void, Error>?
    /// The pause before the next heartbeat; `probe` cuts it short.
    private var heartbeatSleep: Task<Void, Error>?
    /// The first known cause of the current connection's end.
    private var disconnectReason: RemoteDisconnectReason?
    private var socket: (any RemoteSocket)?
    private var monitor: NWPathMonitor?
    private var online = true
    private var networkRoute: String?
    private var networkRevision = 0
    private var generation = UUID()
    private var ref = 0
    private var heartbeatRef: String?
    private var peers: [String: [[String: String]]] = [:]
    private var injectedError: Error?
    private let heartbeatInterval: Duration
    private let deadline: Duration
    private let lateHeartbeatThreshold: Duration
    private let monitorNetwork: Bool

    public init(role: String, device: String,
                credentials: @escaping @MainActor () async throws -> RemoteRealtimeCredentials,
                ready: @escaping @MainActor () async throws -> Void,
                factory: (@MainActor (URL) -> any RemoteSocket)? = nil,
                heartbeatInterval: Duration = .seconds(15), deadline: Duration = .seconds(8),
                lateHeartbeatThreshold: Duration = .seconds(5), monitorNetwork: Bool = true) {
        self.role = role; self.device = device; self.credentials = credentials; self.ready = ready
        self.factory = factory ?? { NativeRemoteSocket(url: $0) }
        self.heartbeatInterval = heartbeatInterval; self.deadline = deadline
        self.lateHeartbeatThreshold = lateHeartbeatThreshold; self.monitorNetwork = monitorNetwork
    }
    public static func retryDelay(attempt: Int, jitter: Double = Double.random(in: 0.8...1.2)) -> Double {
        min(30, pow(2, Double(min(max(attempt, 0), 5))) * max(0.8, min(jitter, 1.2)))
    }
    public static func terminalState(for error: Error) -> RemoteConnectionState? {
        guard let error = error as? RemoteFailure else { return nil }
        switch error {
        // A 401 is not terminal: the next attempt refreshes the token, and a refused refresh ends in `.signedOut`.
        case .signedOut: return .authenticationRequired
        case .keychain where error.isTransientKeychain: return nil
        // Transient `phx_join` rejections, malformed frames, and 403 blips retry with backoff instead of ending the worker.
        case .configuration, .realtimeSetup, .keychain: return .failed
        default: return nil
        }
    }
    private func setState(_ value: RemoteConnectionState) { state = value; onState(value) }
    public func start() {
        guard worker == nil else { return }
        let ticket = UUID(); generation = ticket
        online = !monitorNetwork
        networkRoute = nil
        if monitorNetwork {
            monitor?.cancel()
            let monitor = NWPathMonitor(); self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied
                let route = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                    .map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
                Task { @MainActor in
                    guard let self, self.generation == ticket else { return }
                    self.networkChanged(available: available, route: route)
                }
            }
            monitor.start(queue: DispatchQueue(label: AppIdentity.bundleID + ".remote.network"))
        }
        worker = Task { [weak self] in await self?.run(ticket: ticket) }
    }
    /// A satisfied path can change from Wi-Fi to cellular without becoming offline.
    /// Only the transport is replaced; durable commands are never resubmitted here.
    func networkChanged(available: Bool, route: String) {
        guard worker != nil else {
            if state == .failed, available { start() }
            return
        }
        let routeChanged = networkRoute != nil && networkRoute != route
        let changed = online != available || routeChanged
        online = available; networkRoute = route
        guard changed else { return }
        onEvent(.networkChanged(available: available, routeChanged: routeChanged))
        networkRevision += 1
        noteDisconnect(.networkChanged)
        socket?.close(); retrySleep?.cancel()
        peers = [:]; updatePresence()
        setState(available ? .retrying : .offline)
    }
    /// Checks the connection now: an immediate heartbeat, a reconnect without the rest of the backoff,
    /// or a fresh start when the channel stopped in `.failed`.
    public func probe() {
        if worker == nil {
            if state == .failed { start() }
            return
        }
        guard online else { return }
        retrySleep?.cancel(); heartbeatSleep?.cancel()
    }
    private func noteDisconnect(_ reason: RemoteDisconnectReason) {
        if disconnectReason == nil { disconnectReason = reason }
    }
    public func stop(reason: RemoteDisconnectReason = .stop) {
        if worker != nil { onEvent(.disconnected(reason: reason)) }
        generation = UUID(); worker?.cancel(); worker = nil; retrySleep?.cancel(); retrySleep = nil
        monitor?.cancel(); monitor = nil; socket?.close(); socket = nil
        peers = [:]; updatePresence(); setState(.stopped)
    }
    /// A failed read/publish reconnects and reconciles. It never retries an execution.
    public func recover(from error: Error) {
        guard worker != nil else { return }
        noteDisconnect(.syncFailed)
        injectedError = error; socket?.close(); retrySleep?.cancel()
    }
    private func run(ticket: UUID) async {
        var attempt = 0
        defer {
            if generation == ticket {
                worker = nil
                // After `.failed` the monitor stays, so that a network change can start the channel again.
                if state != .failed { monitor?.cancel(); monitor = nil }
            }
        }
        while generation == ticket, !Task.isCancelled {
            let revision = networkRevision
            do {
                guard online else { throw URLError(.notConnectedToInternet) }
                setState(.connecting)
                let auth = try await credentials()
                try Task.checkCancellation()
                guard generation == ticket else { return }
                guard revision == networkRevision, online else { continue }
                let connection = ClosingRemoteSocket(factory(auth.url)); socket = connection
                let began = ContinuousClock.now
                do { try await connected(connection, auth: auth, ticket: ticket, attempt: attempt + 1) }
                catch {
                    if ContinuousClock.now - began > .seconds(60) { attempt = 0 }
                    throw error
                }
            } catch {
                guard generation == ticket, !Task.isCancelled else { return }
                let opened = socket != nil
                socket?.close(); socket = nil; peers = [:]; updatePresence()
                let cause = injectedError ?? error; injectedError = nil
                let terminal = Self.terminalState(for: cause)
                if terminal == .authenticationRequired { onEvent(.disconnected(reason: .authRequired)) }
                // Without a socket this attempt never reached the server; `onError` and `onState` report it.
                else if opened { onEvent(.disconnected(reason: disconnectReason ?? .socketError)) }
                if let terminal { setState(terminal); onError(cause); return }
                setState(online ? .retrying : .offline)
                if online, revision != networkRevision { attempt = 0; continue }
                onError(cause)
                let delay = Self.retryDelay(attempt: attempt); attempt = min(attempt + 1, 6)
                let sleep = Task { try await Task.sleep(for: .seconds(delay)) }; retrySleep = sleep
                _ = try? await sleep.value
                retrySleep = nil
            }
        }
    }
    private func send(_ connection: any RemoteSocket, topic: String, event: String,
                      payload: [String: Any], join: String? = nil, reference: String? = nil) async throws -> String {
        ref += 1; let id = reference ?? String(ref)
        var object: [String: Any] = ["topic": topic, "event": event, "payload": payload, "ref": id]
        if let join { object["join_ref"] = join }
        let data = try JSONSerialization.data(withJSONObject: object)
        sentBytes += data.count
        try await connection.send(String(decoding: data, as: UTF8.self))
        return id
    }
    private func connected(_ connection: any RemoteSocket, auth: RemoteRealtimeCredentials, ticket: UUID, attempt: Int) async throws {
        let topic = "realtime:remote:" + auth.owner.lowercased()
        let join = UUID().uuidString
        heartbeatRef = nil; injectedError = nil; disconnectReason = nil
        setState(.subscribing)
        var subscribed = false
        var replicationReady = false
        var synchronized = false
        let timeout = Task {
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled, generation == ticket else { return }
            noteDisconnect(.subscribeTimeout); connection.close()
        }
        var heartbeat: Task<Void, Never>?
        defer { timeout.cancel(); heartbeat?.cancel(); connection.close() }
        _ = try await send(connection, topic: topic, event: "phx_join", payload: [
            "config": ["private": true, "broadcast": ["ack": false, "self": false, "replication_ready": true],
                       "presence": ["enabled": true, "key": role + ":" + device]],
            "access_token": auth.token
        ], join: join, reference: join)
        defer { if presenceChannel?.join == join { presenceChannel = nil } }
        let voiceTopic = "realtime:dictation:" + auth.owner.lowercased()
        let voiceJoin = UUID().uuidString
        defer { if voiceChannel?.join == voiceJoin { voiceChannel = nil } }
        if onVoice != nil || onLive != nil {
            _ = try await send(connection, topic: voiceTopic, event: "phx_join", payload: [
                "config": ["private": true, "broadcast": ["ack": false, "self": false]],
                "access_token": auth.token
            ], join: voiceJoin, reference: voiceJoin)
        }
        var token = auth.token
        while generation == ticket, !Task.isCancelled {
            let text = try await connection.receive()
            try Task.checkCancellation()
            guard generation == ticket else { return }
            receivedBytes += text.utf8.count
            guard text.utf8.count <= 256 * 1024,
                  let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let event = message["event"] as? String,
                  let payload = message["payload"] as? [String: Any] else { throw RemoteFailure.realtimeProtocol }
            let messageTopic = message["topic"] as? String
            let reference = message["ref"] as? String
            if messageTopic == "phoenix", event == "phx_reply", reference == heartbeatRef,
               payload["status"] as? String == "ok" { heartbeatRef = nil; continue }
            if messageTopic == voiceTopic {
                if event == "phx_reply", reference == voiceJoin, payload["status"] as? String == "ok" {
                    voiceChannel = (voiceTopic, voiceJoin)
                } else if event == "broadcast", voiceChannel?.join == voiceJoin,
                          let packet = payload["payload"] as? [String: String] {
                    switch payload["event"] as? String {
                    case "voice": onVoice?(packet)
                    case "live": onLive?(packet)
                    default: break
                    }
                } else if event == "phx_error" || event == "phx_close" { voiceChannel = nil }
                continue
            }
            guard messageTopic == topic else { continue }
            if let incomingJoin = message["join_ref"] as? String, incomingJoin != join { continue }
            switch event {
            case "phx_reply" where reference == join:
                guard !subscribed else { continue }
                guard payload["status"] as? String == "ok" else { noteDisconnect(.channelError); throw RemoteFailure.realtimeProtocol }
                subscribed = true
                heartbeat = Task { [weak self] in
                    guard let self else { return }
                    do {
                        while !Task.isCancelled {
                            try await pauseBeforeHeartbeat()
                            let current = try await credentials()
                            try Task.checkCancellation()
                            guard generation == ticket else { return }
                            if current.token != token {
                                _ = try await send(connection, topic: topic, event: "access_token",
                                                   payload: ["access_token": current.token], join: join)
                                if voiceChannel?.join == voiceJoin {
                                    _ = try await send(connection, topic: voiceTopic, event: "access_token",
                                                       payload: ["access_token": current.token], join: voiceJoin)
                                }
                                token = current.token
                            }
                            let beat = UUID().uuidString
                            heartbeatRef = beat
                            _ = try await send(connection, topic: "phoenix", event: "heartbeat", payload: [:], reference: beat)
                            try await Task.sleep(for: deadline)
                            try Task.checkCancellation()
                            guard heartbeatRef == nil else { noteDisconnect(.heartbeatTimeout); throw RemoteFailure.realtimeTimeout }
                        }
                    } catch {
                        guard !Task.isCancelled, generation == ticket else { return }
                        injectedError = error; connection.close()
                    }
                }
                presenceChannel = (topic, join)
                try await track(connection, topic: topic, join: join)
            case "phx_error", "phx_close":
                noteDisconnect(event == "phx_error" ? .channelError : .channelClosed)
                throw URLError(.networkConnectionLost)
            case "system":
                if ["error", "timeout"].contains(payload["status"] as? String ?? "") {
                    noteDisconnect(.systemError); throw URLError(.networkConnectionLost)
                }
                if payload["extension"] as? String == "system", payload["status"] as? String == "ok" { replicationReady = true }
            case "broadcast" where subscribed:
                guard payload["event"] as? String == "changed", let data = payload["payload"] as? [String: Any],
                      let entity = data["entity"] as? String, ["device", "command", "web"].contains(entity),
                      let id = data["device"] as? String, UUID(uuidString: id) != nil else { continue }
                onChange(RemoteInvalidation(entity: entity, device: id, command: data["id"] as? String, status: data["status"] as? String,
                                            chat: data["chat"] as? String))
            case "presence_state" where subscribed:
                peers = payload.compactMapValues { ($0 as? [String: Any])?["metas"] as? [[String: String]] }
                updatePresence()
            case "presence_diff" where subscribed:
                let joins = payload["joins"] as? [String: [String: Any]] ?? [:]
                let leaves = payload["leaves"] as? [String: [String: Any]] ?? [:]
                for (key, value) in joins { peers[key, default: []] += value["metas"] as? [[String: String]] ?? [] }
                for (key, value) in leaves {
                    let refs = Set((value["metas"] as? [[String: String]] ?? []).compactMap { $0["phx_ref"] })
                    peers[key]?.removeAll { $0["phx_ref"].map(refs.contains) == true }
                }
                updatePresence()
            default: break // Data, never executable instructions or command approval.
            }
            if subscribed, replicationReady, !synchronized {
                synchronized = true; timeout.cancel()
                setState(.syncing)
                do { try await ready() } catch { if generation == ticket { noteDisconnect(.syncFailed) }; throw error }
                try Task.checkCancellation()
                guard generation == ticket else { return }
                setState(.connected)
                onEvent(.connected(attempt: attempt))
            }
        }
    }
    private func pauseBeforeHeartbeat() async throws {
        let began = ContinuousClock.now
        let sleep = Task { [heartbeatInterval] in try await Task.sleep(for: heartbeatInterval) }
        heartbeatSleep = sleep
        // A pause that `probe` cut short ends here like a complete one.
        await withTaskCancellationHandler { _ = await sleep.result } onCancel: { sleep.cancel() }
        if heartbeatSleep == sleep { heartbeatSleep = nil }
        try Task.checkCancellation()
        let elapsed = ContinuousClock.now - began
        if elapsed > heartbeatInterval + lateHeartbeatThreshold {
            onEvent(.lateHeartbeat(expectedSeconds: heartbeatInterval / .seconds(1), actualSeconds: elapsed / .seconds(1)))
        }
    }
    private func updatePresence() {
        var value = RemotePresence(), stored: Set<String> = []
        for meta in peers.values.flatMap({ $0 }) {
            guard let id = meta["device"] else { continue }
            if meta["role"] == "mac" { value.macs.insert(id.lowercased()) }
            if meta["role"] == "phone" {
                value.phones.insert(id)
                if meta["live"] != "1" { stored.insert(id) }
            }
        }
        // A dropped connection can linger next to the current one; both must take live packets.
        value.livePhones = value.phones.subtracting(stored)
        if value != presence { presence = value; onPresence(value) }
    }
}
