import Darwin
import Foundation
import os

// The forwarded ports of the bridge are open to every account of this Mac. Only processes of the user who paired the bridge may use them.

/// An IPv4 or IPv6 address with a port.
public struct LocalSocketAddress: Hashable, Sendable {
    /// 4 or 16 bytes, in network order.
    let bytes: [UInt8]
    let port: UInt16

    init?(_ storage: sockaddr_storage) {
        var storage = storage
        switch Int32(storage.ss_family) {
        case AF_INET:
            let address = withUnsafeBytes(of: &storage) { $0.loadUnaligned(as: sockaddr_in.self) }
            bytes = withUnsafeBytes(of: address.sin_addr) { Array($0) }
            port = UInt16(bigEndian: address.sin_port)
        case AF_INET6:
            let address = withUnsafeBytes(of: &storage) { $0.loadUnaligned(as: sockaddr_in6.self) }
            bytes = withUnsafeBytes(of: address.sin6_addr) { Array($0) }
            port = UInt16(bigEndian: address.sin6_port)
        default: return nil
        }
    }

    /// An IPv6 socket that is connected to an IPv4 address has the IPv4 flag.
    fileprivate func matches(_ port: Int32, v4: in4in6_addr, v6: in6_addr, isV4: Bool) -> Bool {
        guard self.port == UInt16(bigEndian: UInt16(truncatingIfNeeded: port)), bytes.count == (isV4 ? 4 : 16) else { return false }
        return isV4 ? withUnsafeBytes(of: v4.i46a_addr4) { $0.elementsEqual(bytes) } : withUnsafeBytes(of: v6) { $0.elementsEqual(bytes) }
    }
}

/// Both ends of a connection the bridge accepted.
public struct LocalSocketPair: Hashable, Sendable {
    public let peer: LocalSocketAddress
    public let local: LocalSocketAddress

    /// Nil when the peer is already gone.
    public init?(accepted descriptor: Int32) {
        var peer = sockaddr_storage(), local = sockaddr_storage()
        guard Self.read(&peer, { getpeername(descriptor, $0, $1) }), Self.read(&local, { getsockname(descriptor, $0, $1) }),
              let peer = LocalSocketAddress(peer), let local = LocalSocketAddress(local) else { return nil }
        self.peer = peer; self.local = local
    }

    private static func read(_ storage: inout sockaddr_storage, _ call: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) -> Bool {
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, &length) == 0 }
        }
    }
}

/// Finds the process at the other end of a loopback connection. Every doubt, such as a peer that left, is a refusal.
public final class LocalSocketOwnerVerifier: Sendable {
    public enum Match: Equatable, Sendable {
        /// Among the processes that connected a short time ago.
        case cached
        /// In a scan of all processes of the user.
        case scanned
    }

    private let uid: uid_t
    private let cacheLifetime: Duration
    /// PID -> its last match. Only an order of search: the socket and the owner are read again each time, so a reused PID proves nothing.
    private let recent = OSAllocatedUnfairLock(initialState: [pid_t: ContinuousClock.Instant]())
    private let queue = DispatchQueue(label: "switchboard.bridge.socket-owner", attributes: .concurrent)

    public init(uid: uid_t = getuid(), cacheLifetime: Duration = .seconds(60)) { self.uid = uid; self.cacheLifetime = cacheLifetime }

    /// Off the caller's thread: a full scan takes milliseconds.
    public func isAllowed(_ pair: LocalSocketPair) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.match(pair) != nil) }
        }
    }

    public func match(_ pair: LocalSocketPair) -> Match? {
        let now = ContinuousClock.now, lifetime = cacheLifetime
        let cached = recent.withLock { recent in
            recent = recent.filter { $0.value.duration(to: now) < lifetime }
            return recent.sorted { $0.value > $1.value }.map(\.key)
        }
        if let pid = cached.first(where: { ProcessSockets.owner(of: $0) == uid && Self.holds($0, pair) }) {
            recent.withLock { $0[pid] = now }
            return .cached
        }
        let known = Set(cached)
        guard let pid = ProcessSockets.pids(of: uid).first(where: { !known.contains($0) && Self.holds($0, pair) }),
              ProcessSockets.owner(of: pid) == uid else { return nil }
        recent.withLock { $0[pid] = now }
        return .scanned
    }

    /// Our own accepted socket has the two ends the other way round, so it never matches.
    private static func holds(_ pid: pid_t, _ pair: LocalSocketPair) -> Bool {
        ProcessSockets.firstTCP(of: pid) { info in
            let ends = info.tcpsi_ini, isV4 = Int32(ends.insi_vflag) & INI_IPV4 != 0
            return pair.peer.matches(ends.insi_lport, v4: ends.insi_laddr.ina_46, v6: ends.insi_laddr.ina_6, isV4: isV4)
                && pair.local.matches(ends.insi_fport, v4: ends.insi_faddr.ina_46, v6: ends.insi_faddr.ina_6, isV4: isV4) ? true : nil
        } ?? false
    }
}

/// `libproc`: the processes of a user and their TCP sockets. macOS shows an ordinary user only the sockets of their own processes.
enum ProcessSockets {
    static func pids(of uid: uid_t) -> [pid_t] {
        var count = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        count = proc_listpids(UInt32(PROC_UID_ONLY), uid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(count)) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    static func owner(of pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info.pbi_uid : nil
    }

    static func name(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self)).lastPathComponent
    }

    /// The first result that is not nil.
    static func firstTCP<Result>(of pid: pid_t, _ body: (tcp_sockinfo) -> Result?) -> Result? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return nil }
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, length) == length,
                  socket.psi.soi_kind == SOCKINFO_TCP else { continue }
            if let result = body(socket.psi.soi_proto.pri_tcp) { return result }
        }
        return nil
    }

    /// The process behind each port of this user that takes loopback connections; ports of one interface address do not.
    static func loopbackListeners() -> [UInt16: pid_t] {
        var found: [UInt16: pid_t] = [:]
        for pid in pids(of: getuid()) {
            _ = firstTCP(of: pid) { info -> Never? in
                guard info.tcpsi_state == TSI_S_LISTEN, isLoopbackOrAny(info.tcpsi_ini) else { return nil }
                let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: info.tcpsi_ini.insi_lport))
                if found[port] == nil { found[port] = pid }
                return nil
            }
        }
        return found
    }

    private static func isLoopbackOrAny(_ socket: in_sockinfo) -> Bool {
        // A dual-stack socket has both flags and an IPv6 address.
        guard Int32(socket.insi_vflag) & INI_IPV6 != 0 else {
            let address = UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr)
            return address == INADDR_ANY || address >> 24 == 127
        }
        let bytes = withUnsafeBytes(of: socket.insi_laddr.ina_6) { Array($0) }
        return bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
    }
}
