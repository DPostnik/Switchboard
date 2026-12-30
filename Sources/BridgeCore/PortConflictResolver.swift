import Darwin
import Foundation
import SwitchboardShared

// Which local port stands for a port of the Mac Studio. `localhost:3000` in a browser may reach 127.0.0.1 or ::1, so a port is
// ours only when both are: otherwise one browser would see the remote server and another one a foreign local process.

/// Holds the forwarded ports. It never stops a foreign process: an occupied port gets a stable replacement.
public actor PortConflictResolver {
    public struct Settings: Sendable {
        /// Port P that is occupied here becomes `fallbackBase + P`.
        public var fallbackBase: UInt16 = 40_000
        public var maxAutoForwards = 16
        /// How long a port stays open after the server list lost it; the server itself waits before it drops a port.
        public var grace: Duration = .seconds(6)
        /// `UserDefaults` for the user's choices; nil is the app's own.
        public var defaultsSuite: String?
        public init() {}
    }

    private struct Forward {
        var listener: LoopbackListener?
        var mapping: DirectBridgePortMapping
        /// Opened by a click, not by the server list.
        var isRequested = false
        var release: Task<Void, Never>?
        var isNoticeShown = false
    }

    private static let scanLength = 16, ephemeralAttempts = 8
    private static let releasedKey = "bridge.releasedPorts", fallbackKey = "bridge.fallbackPorts"

    private let environmentId: String
    private let settings: Settings
    /// This user's processes by listening port.
    private let owners: @Sendable () -> [UInt16: pid_t]
    private let onConnection: @Sendable (LocalStream, LocalSocketPair, UInt16) -> Void
    /// Probes and `libproc` scans block, so the actor has its own thread; it also makes every change atomic.
    private let executor = DispatchSerialQueue(label: "switchboard.bridge.ports")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private var forwards: [UInt16: Forward] = [:]
    /// Ports above the limit, first come first served.
    private var queue: [UInt16] = []
    /// Closed by the user until the server list loses the port.
    private var stopped: Set<UInt16> = []
    private var published: [DirectBridgePortMapping] = []
    private let changesContinuation: AsyncStream<[DirectBridgePortMapping]>.Continuation
    /// The newest `mappings` after each change, for one reader.
    public nonisolated let changes: AsyncStream<[DirectBridgePortMapping]>

    init(environmentId: String, settings: Settings, owners: @escaping @Sendable () -> [UInt16: pid_t] = { ProcessSockets.loopbackListeners() },
         onConnection: @escaping @Sendable (LocalStream, LocalSocketPair, UInt16) -> Void) {
        self.environmentId = environmentId; self.settings = settings; self.owners = owners; self.onConnection = onConnection
        (changes, changesContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: ports

    /// By remote port. A queued or failed port has the local port 0.
    public var mappings: [DirectBridgePortMapping] {
        (forwards.values.map(\.mapping) + queue.map { DirectBridgePortMapping(remotePort: $0, localPort: 0, status: .capQueued) })
            .sorted { $0.remotePort < $1.remotePort }
    }

    public func isForwarding(_ port: UInt16) -> Bool { forwards[port]?.listener != nil }

    /// The new server list of the Mac Studio.
    public func update(_ servers: [DirectDevServer]) {
        let ports = servers.flatMap(\.ports), listed = Set(ports.map(\.port)), auto = ports.filter(\.autoForward).map(\.port)
        stopped.formIntersection(listed)
        queue.removeAll { !auto.contains($0) }
        for port in forwards.keys {
            if listed.contains(port) {
                forwards[port]?.release?.cancel()
                forwards[port]?.release = nil
                if auto.contains(port) { forwards[port]?.isRequested = false }
                // The port may be free by now.
                if forwards[port]?.listener == nil { forward(port) }
            } else if forwards[port]?.isRequested == false, forwards[port]?.release == nil {
                forwards[port]?.release = Task { [grace = settings.grace] in
                    guard (try? await Task.sleep(for: grace)) != nil, !Task.isCancelled else { return }
                    self.close(port)
                    self.fill()
                }
            }
        }
        for port in auto where forwards[port] == nil && !queue.contains(port) && !stopped.contains(port) { queue.append(port) }
        fill()
    }

    /// The user opens the port, listed or not; a click is not held back by the limit. `isNoticeDue` is true once for each
    /// replacement of an occupied port: until then the conflict is silent.
    public func open(_ port: UInt16) -> (mapping: DirectBridgePortMapping, isNoticeDue: Bool) {
        stopped.remove(port)
        queue.removeAll { $0 == port }
        let isNew = forwards[port] == nil
        if forwards[port]?.listener == nil { forward(port) }
        if isNew { forwards[port]?.isRequested = true }
        publish()
        guard let forward = forwards[port] else { return (DirectBridgePortMapping(remotePort: port, localPort: 0, status: .error), false) }
        let isNoticeDue = forward.mapping.status == .fallback && forward.mapping.conflictOwner != nil && !forward.isNoticeShown
        if isNoticeDue { forwards[port]?.isNoticeShown = true }
        return (forward.mapping, isNoticeDue)
    }

    /// The user closes the port; the next one in the queue takes its place.
    public func stop(_ port: UInt16) {
        stopped.insert(port)
        queue.removeAll { $0 == port }
        close(port)
        fill()
    }

    /// "Release Port P (Use Fallback)": keeps `port` free for local programs, also after a restart. False takes the port back if it is free.
    public func setReleased(_ port: UInt16, _ isReleased: Bool) {
        var released = Set(stored(Self.releasedKey) as? [Int] ?? [])
        if isReleased { released.insert(Int(port)) } else { released.remove(Int(port)) }
        store(released.sorted(), Self.releasedKey)
        guard let old = forwards[port], isReleased || old.mapping.status != .exact else { return }
        if isReleased, old.mapping.status == .fallback {
            // The replacement stays; from now on it is the user's choice and not a conflict.
            forwards[port]?.mapping = DirectBridgePortMapping(remotePort: port, localPort: old.mapping.localPort, status: .fallback)
        } else if isReleased {
            forward(port)
        } else {
            switch check(port, owners()) {
            case .free(let listener): set(port, listener, DirectBridgePortMapping(remotePort: port, localPort: port, status: .exact))
            case .occupied(let owner, let pid):
                forwards[port]?.mapping.conflictOwner = owner
                forwards[port]?.mapping.conflictPid = pid
                forwards[port]?.mapping.conflictName = pid.flatMap(ProcessSockets.name)
            }
        }
        publish()
    }
    public func isReleased(_ port: UInt16) -> Bool { (stored(Self.releasedKey) as? [Int])?.contains(Int(port)) == true }

    public func closeAll() {
        for port in forwards.keys { close(port) }
        queue = []; stopped = []
        publish()
    }

    // MARK: forwards

    private func fill() {
        var owners: [UInt16: pid_t]?
        while !queue.isEmpty, forwards.values.count(where: { !$0.isRequested }) < settings.maxAutoForwards {
            // One scan serves the whole batch; the other two checks look at the present.
            let known = owners ?? self.owners()
            owners = known
            forward(queue.removeFirst(), known)
        }
        publish()
    }

    private func close(_ port: UInt16) {
        guard let forward = forwards.removeValue(forKey: port) else { return }
        forward.release?.cancel()
        forward.listener?.close()
    }

    private func publish() {
        let current = mappings
        guard current != published else { return }
        published = current
        changesContinuation.yield(current)
    }

    /// Replaces the listener. Connections that came through the old one stay.
    private func set(_ port: UInt16, _ listener: LoopbackListener?, _ mapping: DirectBridgePortMapping) {
        let old = forwards[port]
        forwards[port] = Forward(listener: listener, mapping: mapping, isRequested: old?.isRequested ?? false, release: old?.release)
        old?.listener?.close()
        listener?.start { [onConnection] in onConnection($0, $1, port) }
    }

    private func forward(_ port: UInt16, _ known: [UInt16: pid_t]? = nil) {
        let owners = known ?? self.owners()
        var mapping = DirectBridgePortMapping(remotePort: port, localPort: port, status: .exact)
        if !isReleased(port) {
            switch check(port, owners) {
            case .free(let listener): set(port, listener, mapping); return
            case .occupied(let owner, let pid):
                mapping.conflictOwner = owner
                mapping.conflictPid = pid
                mapping.conflictName = pid.flatMap(ProcessSockets.name)
            }
        }
        let listener = fallback(for: port, owners)
        mapping.localPort = listener?.port ?? 0
        mapping.status = listener == nil ? .error : .fallback
        set(port, listener, mapping)
    }

    // MARK: fallback

    /// The same port as last time, else the first free one of a fixed order, else any. Bookmarks and cookies depend on the port.
    private func fallback(for port: UInt16, _ owners: [UInt16: pid_t]) -> LoopbackListener? {
        let base = max(settings.fallbackBase, 1024), span = 65_536 - Int(base)
        let order = (0..<Self.scanLength).map { UInt16(Int(base) + (Int(port) + $0) % span) }
        var saved = stored(Self.fallbackKey) as? [String: Int] ?? [:]
        let last = saved[String(port)].flatMap(UInt16.init(exactly:)).flatMap { $0 >= 1024 ? $0 : nil }
        let used = Set(forwards.values.compactMap { $0.listener?.port })
        var found: LoopbackListener?
        for candidate in (last.map { [$0] } ?? []) + order where candidate != port && !used.contains(candidate) {
            if case .free(let listener) = check(candidate, owners) { found = listener; break }
        }
        for _ in 0..<Self.ephemeralAttempts where found == nil {
            // Another program may listen on the wildcard address of the port the system chose.
            guard let listener = LoopbackListener(port: 0) else { continue }
            if owners[listener.port] == nil { found = listener } else { listener.close() }
        }
        if let found, found.port != last ?? order[0] {
            saved[String(port)] = Int(found.port)
            store(saved, Self.fallbackKey)
        }
        return found
    }

    private func stored(_ key: String) -> Any? { defaults?.dictionary(forKey: key)?[environmentId] }
    private func store(_ value: Any, _ key: String) {
        var all = defaults?.dictionary(forKey: key) ?? [:]
        all[environmentId] = value
        defaults?.set(all, forKey: key)
    }
    private var defaults: UserDefaults? { settings.defaultsSuite.map { UserDefaults(suiteName: $0) } ?? .standard }

    // MARK: conflict check

    private enum Availability {
        case free(LoopbackListener)
        case occupied(DirectConflictOwner, pid_t?)
    }

    private func check(_ port: UInt16, _ owners: [UInt16: pid_t]) -> Availability {
        // A: names the process, but sees only those of this user.
        if let pid = owners[port] { return .occupied(.sameUser, pid) }
        // B: also finds other users and `0.0.0.0`, which a bind to 127.0.0.1 can pass by.
        if LoopbackProbe.isAnswering(port) { return .occupied(.otherUser, nil) }
        // C: takes the port, or proves that somebody holds it without listening.
        guard let listener = LoopbackListener(port: port) else { return .occupied(.otherUser, nil) }
        return .free(listener)
    }
}

// MARK: loopback sockets

private enum LoopbackFamily: CaseIterable {
    case v6, v4

    func socket() -> Int32? {
        let descriptor = Darwin.socket(self == .v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        return descriptor
    }

    func withAddress<Result>(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        func call<Address>(_ address: Address) -> Result {
            withUnsafePointer(to: address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<Address>.size)) }
            }
        }
        if self == .v6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            return call(address)
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        return call(address)
    }
}

private enum LoopbackProbe {
    private static let timeout: Duration = .milliseconds(50)

    /// Whether somebody takes connections on 127.0.0.1 or ::1. A free loopback port refuses at once, so silence is a full or stuck listener.
    static func isAnswering(_ port: UInt16) -> Bool {
        let sockets = LoopbackFamily.allCases.compactMap { family in family.socket().map { (family, $0) } }
        defer { sockets.forEach { Darwin.close($0.1) } }
        var pending: [pollfd] = []
        for (family, descriptor) in sockets {
            if family.withAddress(port, { Darwin.connect(descriptor, $0, $1) }) == 0 {
                if !isSelfConnected(descriptor) { return true }
            } else if errno == EINPROGRESS {
                pending.append(pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0))
            }
        }
        let deadline = ContinuousClock.now + timeout
        while !pending.isEmpty {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { return true }
            let ready = poll(&pending, nfds_t(pending.count), max(1, Int32(left / .milliseconds(1))))
            if ready < 0, errno != EINTR { return true }
            guard ready > 0 else { continue }
            for item in pending where item.revents != 0 {
                var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(item.fd, SOL_SOCKET, SO_ERROR, &error, &length)
                if error == 0, !isSelfConnected(item.fd) { return true }
            }
            pending.removeAll { $0.revents != 0 }
        }
        return false
    }

    /// A connection to a free port of the ephemeral range can get that port as its own source and reach itself.
    private static func isSelfConnected(_ descriptor: Int32) -> Bool {
        LocalSocketPair(accepted: descriptor).map { $0.peer == $0.local } ?? false
    }
}

/// Listens on `[::1]` and `127.0.0.1` with one port number.
final class LoopbackListener: Sendable {
    let port: UInt16
    private let descriptors: [Int32]
    private let sources: [any DispatchSourceRead]
    private let queue = DispatchQueue(label: "switchboard.bridge.accept")
    private let closed = DispatchGroup()

    /// Port 0 lets the system choose. Nil when either address is taken.
    init?(port: UInt16) {
        var port = port, descriptors: [Int32] = []
        for family in LoopbackFamily.allCases {
            guard let descriptor = Self.bind(family, port) else {
                descriptors.forEach { Darwin.close($0) }
                return nil
            }
            descriptors.append(descriptor)
            if port == 0 { port = Self.port(of: descriptor) }
        }
        guard descriptors.allSatisfy({ listen($0, 128) == 0 }) else {
            descriptors.forEach { Darwin.close($0) }
            return nil
        }
        self.port = port
        self.descriptors = descriptors
        sources = descriptors.map { [queue] in DispatchSource.makeReadSource(fileDescriptor: $0, queue: queue) }
        for (source, descriptor) in zip(sources, descriptors) {
            closed.enter()
            source.setCancelHandler { [closed] in Darwin.close(descriptor); closed.leave() }
            source.activate()
        }
    }
    deinit { sources.forEach { $0.cancel() } }

    private static func bind(_ family: LoopbackFamily, _ port: UInt16) -> Int32? {
        guard let descriptor = family.socket() else { return nil }
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        // Only for connections of the last listener that still wait to expire; the probe before has ruled out a live one.
        // SO_REUSEPORT would let us share the port with a foreign process.
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, size)
        if family == .v6, setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &on, size) != 0 { Darwin.close(descriptor); return nil }
        guard family.withAddress(port, { Darwin.bind(descriptor, $0, $1) }) == 0 else { Darwin.close(descriptor); return nil }
        return descriptor
    }

    private static func port(of descriptor: Int32) -> UInt16 {
        var address = sockaddr_in6(), length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return result == 0 ? UInt16(bigEndian: address.sin6_port) : 0
    }

    func start(_ handler: @escaping @Sendable (LocalStream, LocalSocketPair) -> Void) {
        queue.async { [sources, descriptors] in
            for (source, listening) in zip(sources, descriptors) where !source.isCancelled {
                // The event is level-triggered: connections that came before are reported too.
                source.setEventHandler {
                    while true {
                        let descriptor = accept(listening, nil, nil)
                        if descriptor < 0, errno == EINTR || errno == ECONNABORTED { continue }
                        guard descriptor >= 0 else { return }
                        guard let pair = LocalSocketPair(accepted: descriptor) else { Darwin.close(descriptor); continue }
                        handler(LocalStream(descriptor), pair)
                    }
                }
            }
        }
    }

    /// The port is free when this returns.
    func close() {
        sources.forEach { $0.cancel() }
        closed.wait()
    }
}
