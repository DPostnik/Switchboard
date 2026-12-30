import Foundation
import Darwin
import SwitchboardShared

/// One address a process listens on.
public struct ListeningEndpoint: Hashable, Sendable {
    public var port: UInt16
    public var addressKind: DirectListeningAddressKind
    public init(port: UInt16, addressKind: DirectListeningAddressKind) { self.port = port; self.addressKind = addressKind }
}

/// A process started by an agent that listens on a TCP port: a dev server, a preview, a debugger.
public struct AgentServer: Identifiable, Sendable, Equatable {
    public var record: ProcessRecord
    /// By port; a port that listens on IPv4 and IPv6 has two.
    public var endpoints: [ListeningEndpoint]
    /// Working directory of the process; attributes servers of agents that do not label chats (Codex).
    public var directory: String?
    public init(record: ProcessRecord, endpoints: [ListeningEndpoint], directory: String? = nil) {
        self.record = record; self.endpoints = endpoints; self.directory = directory
    }
    public init(record: ProcessRecord, ports: [UInt16], directory: String? = nil) {
        self.init(record: record, endpoints: ports.map { ListeningEndpoint(port: $0, addressKind: .ipv4Loopback) }, directory: directory)
    }
    /// Listening ports, ascending; the first one is the server's address.
    public var ports: [UInt16] { Set(endpoints.map(\.port)).sorted() }
    public var id: String { "\(record.pid)-\(record.started.timeIntervalSince1970)" }
    public var port: UInt16 { endpoints.map(\.port).min() ?? 0 }
    public static func url(_ port: UInt16) -> URL { URL(string: "http://localhost:\(port)")! }
    public var url: URL { Self.url(port) }
    /// Short name: the script for an interpreter (`node …/next dev` -> `next`), otherwise the executable.
    public var name: String { AgentServers.name(command: record.command, path: record.path) }
}

public enum AgentServers {
    /// Labelled processes of this app instance with listening ports. The agent CLIs themselves (children of the app)
    /// and Chrome for Testing are not servers the user started.
    public static func select(_ candidates: [(record: ProcessRecord, ports: [UInt16], directory: String?)],
                              instance: String = ProcessLabels.instance,
                              selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) -> [AgentServer] {
        select(candidates.map { AgentServer(record: $0.record, ports: $0.ports, directory: $0.directory) }, instance: instance, selfPID: selfPID)
    }

    static func select(_ candidates: [AgentServer], instance: String = ProcessLabels.instance,
                       selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) -> [AgentServer] {
        candidates.compactMap { candidate in
            let record = candidate.record
            guard !candidate.endpoints.isEmpty, record.labelsRead, record.instance == instance, record.parent != selfPID,
                  !ProcessSelection.excluded(record, selfPID: selfPID) else { return nil }
            let endpoints = Set(candidate.endpoints).sorted { ($0.port, $0.addressKind.rawValue) < ($1.port, $1.addressKind.rawValue) }
            return AgentServer(record: record, endpoints: endpoints, directory: candidate.directory)
        }
        .sorted { ($0.port, $0.record.pid) < ($1.port, $1.record.pid) }
    }

    /// Servers of one chat: the ones labelled with its agent session, and unlabelled ones (Codex runs every chat in
    /// one process) that work inside the chat's folder.
    public static func servers(_ all: [AgentServer], chat label: String?, folder: String?) -> [AgentServer] {
        all.filter { server in
            if let chat = server.record.chat { return chat == label }
            guard let folder, let directory = server.directory else { return false }
            return contains(folder, directory)
        }
    }
    /// Whether the directory is the folder or inside it; nothing belongs to `/`.
    public static func contains(_ folder: String, _ directory: String) -> Bool {
        let root = URL(fileURLWithPath: folder).standardizedFileURL.pathComponents
        let path = URL(fileURLWithPath: directory).standardizedFileURL.pathComponents
        return root.count > 1 && path.count >= root.count && Array(path.prefix(root.count)) == root
    }

    /// The server and its descendants (workers, watchers), stopped together.
    public static func tree(of server: ProcessRecord, in table: [ProcessRecord]) -> [ProcessRecord] {
        var children: [Int32: [ProcessRecord]] = [:]
        for record in table { children[record.parent, default: []].append(record) }
        var result = [server], queue = [server.pid], seen: Set<Int32> = [server.pid]
        while let pid = queue.popLast() {
            for child in children[pid] ?? [] where seen.insert(child.pid).inserted {
                result.append(child); queue.append(child.pid)
            }
        }
        return result
    }

    private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby", "php", "java", "npx", "uv", "uvx"]

    public static func name(command: String, path: String) -> String {
        let words = command.split(separator: " ").map(String.init)
        let executable = URL(fileURLWithPath: words.first ?? path).lastPathComponent
        let base = executable.split(separator: ".").first.map(String.init) ?? executable
        if interpreters.contains(base) || base.hasPrefix("python"),
           let script = words.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            let file = URL(fileURLWithPath: script).lastPathComponent
            for suffix in [".js", ".mjs", ".cjs", ".ts", ".py", ".rb"] where file.hasSuffix(suffix) {
                return String(file.dropLast(suffix.count))
            }
            return file
        }
        return executable.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : executable
    }

    /// Scans this user's processes: listening sockets first (cheap), labels only for processes that have them.
    public static func current() -> [AgentServer] {
        select(listening { !$0.isEmpty }.map { AgentServer(record: $0.record, endpoints: $0.endpoints, directory: directory($0.record.pid)) })
    }

    /// This user's processes that listen on the port, agents' or not.
    public static func listeners(on port: UInt16) -> [ProcessRecord] {
        listening { $0.contains { $0.port == port } }.map(\.record)
    }

    /// A process whose port gives control over this Mac or its agents: Switchboard, a `nono` proxy, a browser with a debugging port.
    public static func isSensitive(_ record: ProcessRecord, selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) -> Bool {
        ProcessSelection.excluded(record, selfPID: selfPID) || URL(fileURLWithPath: record.path).lastPathComponent == "nono"
            || record.command.contains("--remote-debugging-port")
    }

    private static func listening(where isWanted: ([ListeningEndpoint]) -> Bool) -> [(record: ProcessRecord, endpoints: [ListeningEndpoint])] {
        let uid = getuid()
        var count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        var buffer: [UInt8] = []
        var found: [(record: ProcessRecord, endpoints: [ListeningEndpoint])] = []
        for pid in pids.prefix(Int(count) / MemoryLayout<pid_t>.size) where pid > 0 {
            guard let info = ProcessTable.info(pid), info.uid == uid, !info.zombie else { continue }
            let endpoints = listeningEndpoints(pid)
            guard isWanted(endpoints) else { continue }
            if buffer.isEmpty { buffer = [UInt8](repeating: 0, count: ProcessTable.argmax) }
            let labels = ProcessTable.arguments(pid, buffer: &buffer)
            var record = ProcessRecord(pid: pid, parent: info.parent, started: info.started,
                                       path: ProcessTable.executablePath(pid) ?? labels?.path ?? "",
                                       command: labels?.command ?? "", labelsRead: labels != nil)
            record.chat = labels?.environment[ProcessLabels.chatKey]
            record.instance = labels?.environment[ProcessLabels.instanceKey]
            record.owner = labels?.environment[ProcessLabels.ownerKey].flatMap { Int32($0) }
            found.append((record, endpoints))
        }
        return found
    }

    /// TCP ports the process listens on (IPv4 and IPv6).
    public static func listeningPorts(_ pid: pid_t) -> [UInt16] { Set(listeningEndpoints(pid).map(\.port)).sorted() }

    public static func listeningEndpoints(_ pid: pid_t) -> [ListeningEndpoint] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return [] }
        var endpoints: [ListeningEndpoint] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, length) == length,
                  socket.psi.soi_kind == SOCKINFO_TCP, socket.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let address = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: address.insi_lport))
            if port > 0 { endpoints.append(ListeningEndpoint(port: port, addressKind: addressKind(address))) }
        }
        return endpoints
    }

    private static func addressKind(_ socket: in_sockinfo) -> DirectListeningAddressKind {
        // A dual-stack socket has both flags and an IPv6 address.
        guard Int32(socket.insi_vflag) & INI_IPV6 != 0 else {
            switch UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr) {
            case INADDR_ANY: return .ipv4Any
            case let address where address >> 24 == 127: return .ipv4Loopback
            default: return .specific
            }
        }
        let bytes = withUnsafeBytes(of: socket.insi_laddr.ina_6) { Array($0) }
        guard bytes.dropLast().allSatisfy({ $0 == 0 }) else { return .specific }
        return bytes.last == 0 ? .ipv6Any : bytes.last == 1 ? .ipv6Loopback : .specific
    }

    static func directory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let length = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, length) == length else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}

/// Turns scans into a list that does not flicker: a new port must last for two scans before it is forwarded by itself, and a port
/// that disappears stays for a while, so a restarted server with a new PID keeps its place.
public struct AgentServersStabilityTracker: Sendable {
    /// A server with the chat it belongs to.
    public struct Attributed: Equatable, Sendable {
        public var chat: String
        public var server: AgentServer
        /// By the label of the process, not by its folder.
        public var isLabelled: Bool
        public init(chat: String, server: AgentServer, isLabelled: Bool) { self.chat = chat; self.server = server; self.isLabelled = isLabelled }
    }
    public struct Entry: Equatable, Sendable {
        public fileprivate(set) var source: Attributed
        public fileprivate(set) var endpoint: ListeningEndpoint
        public fileprivate(set) var isStable: Bool
        fileprivate var firstSeen: ContinuousClock.Instant
        fileprivate var missingSince: ContinuousClock.Instant?
    }
    private struct Key: Hashable { var chat: String; var port: UInt16 }

    /// Chrome DevTools and Node inspector ports: listed, but never forwarded without a click.
    public static let debuggerPorts: Set<UInt16> = [9222, 9223, 9229, 9230]
    static let dropDelay: Duration = .seconds(6)
    /// Below the shortest interval between scheduled scans, and above the gap to a forced one, which must not confirm a port at once.
    static let confirmationDelay: Duration = .milliseconds(900)
    private static let interval: Duration = .seconds(3), fastInterval: Duration = .seconds(1), slowInterval: Duration = .seconds(5)
    private static let fastPeriod: Duration = .seconds(15), slowScan: Duration = .milliseconds(50)

    private var known: [Key: Entry] = [:]
    private var lastDrop: ContinuousClock.Instant?

    public init() {}

    public var entries: [Entry] {
        known.values.sorted { ($0.endpoint.port, $0.source.chat) < ($1.endpoint.port, $1.source.chat) }
    }

    public mutating func update(_ found: [Attributed], at now: ContinuousClock.Instant = .now) {
        var seen: Set<Key> = []
        for source in found {
            for port in source.server.ports {
                let key = Key(chat: source.chat, port: port)
                // Workers of one server share its socket; the first process stands for them.
                guard seen.insert(key).inserted else { continue }
                let old = known[key], firstSeen = old?.firstSeen ?? now
                let isStable = old?.isStable == true || firstSeen.duration(to: now) >= Self.confirmationDelay && !Self.debuggerPorts.contains(port)
                known[key] = Entry(source: source, endpoint: ListeningEndpoint(port: port, addressKind: Self.widest(source.server, port)),
                                   isStable: isStable, firstSeen: firstSeen)
            }
        }
        for (key, entry) in known where !seen.contains(key) {
            let missingSince = entry.missingSince ?? now
            if entry.missingSince == nil { lastDrop = now }
            known[key]?.missingSince = missingSince
            if !entry.isStable || missingSince.duration(to: now) >= Self.dropDelay { known[key] = nil }
        }
    }

    /// The pause before the next scan; `scan` is how long the last one took.
    public func interval(at now: ContinuousClock.Instant = .now, scan: Duration) -> Duration {
        if scan > Self.slowScan { return Self.slowInterval }
        guard let lastDrop, lastDrop.duration(to: now) < Self.fastPeriod else { return Self.interval }
        return Self.fastInterval
    }

    /// One kind stands for all addresses of the port: the one that accepts the most.
    private static func widest(_ server: AgentServer, _ port: UInt16) -> DirectListeningAddressKind {
        let kinds = server.endpoints.filter { $0.port == port }.map(\.addressKind)
        return [.ipv6Any, .ipv4Any, .ipv4Loopback, .ipv6Loopback].first(where: kinds.contains) ?? .specific
    }
}
