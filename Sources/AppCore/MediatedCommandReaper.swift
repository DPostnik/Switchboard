import Foundation
import Darwin

/// Ends mediated commands (`gh`, `git`, …) whose caller is gone. nono 0.83.0 runs such a command outside the session's
/// sandbox, as a child of its supervisor, while the session holds only a shim. Stopping a background task ends the shim:
/// nono leaves the command running, and Seatbelt refuses the session's own signal to it. The app is outside the boundary,
/// so it does this instead of a wider signal rule in the profile.
public enum MediatedCommandReaper {
    struct Entry: Hashable, Sendable {
        let pid: Int32, parent: Int32, group: Int32
        let started: Date
        let path: String
        let argv: [String]
    }

    /// Runs `stopAbandoned` after an agent stopped commands of its session. Later passes cover shims that take a moment to exit.
    public static func sweep(supervisor: Int32, names: Set<String>, after delays: [Duration] = [.zero, .seconds(1), .seconds(4)]) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for delay in delays {
                guard (try? await Task.sleep(for: delay)) != nil else { return }
                await stopAbandoned(supervisor: supervisor, names: names)
            }
        }
    }

    /// Stops the commands of `supervisor` (the PID of a worker's `nono run`) that no live shim waits for; `names` are the
    /// plan's mediated commands. Two snapshots must agree, so a command that is just ending with its shim is left alone.
    @discardableResult
    public static func stopAbandoned(supervisor: Int32, names: Set<String>, confirmAfter: Duration = .milliseconds(250)) async -> [Int32] {
        guard supervisor > 1, !names.isEmpty else { return [] }
        let first = Set(abandoned(in: snapshot(supervisor: supervisor), supervisor: supervisor, names: names))
        guard !first.isEmpty, (try? await Task.sleep(for: confirmAfter)) != nil else { return [] }
        let confirmed = abandoned(in: snapshot(supervisor: supervisor), supervisor: supervisor, names: names).filter(first.contains)
        for entry in confirmed {
            ExternalSandboxLog.logger.notice("Stopping mediated command \(name(entry), privacy: .public) (pid \(entry.pid)): its caller is gone")
            ProcessGroupTerminator.terminate(group: entry.pid)
        }
        return confirmed.map(\.pid)
    }

    /// Pure selection. The agent is a child of the supervisor too: `names` and the own process group keep it out.
    static func abandoned(in table: [Entry], supervisor: Int32, names: Set<String>) -> [Entry] {
        let shims = table.filter { isShim($0.path, supervisor: supervisor) }
        return table.filter { entry in
            guard entry.parent == supervisor, entry.group == entry.pid, names.contains(name(entry)) else { return false }
            return !shims.contains { shim in
                // The command starts after its shim, and nono may insert arguments before the caller's (`argv_prepend`).
                // A shim with unreadable arguments may belong to any command of its name.
                URL(fileURLWithPath: shim.path).lastPathComponent == name(entry) && shim.started <= entry.started
                    && entry.argv.dropFirst().reversed().starts(with: shim.argv.dropFirst().reversed())
            }
        }
    }

    /// nono puts each session's shims in `/private/tmp/nono-tool-sandbox-<supervisor PID>-<time>-<id>/shims`.
    static func isShim(_ path: String, supervisor: Int32) -> Bool {
        path.contains("/nono-tool-sandbox-\(supervisor)-") && path.contains("/shims/")
    }

    private static func name(_ entry: Entry) -> String { entry.argv.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "" }

    /// The children of the supervisor and the shims of its session.
    static func snapshot(supervisor: Int32) -> [Entry] {
        let uid = getuid()
        var count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: ProcessTable.argmax)
        return pids.prefix(Int(count) / MemoryLayout<pid_t>.size).filter { $0 > 1 }.compactMap { pid in
            guard let info = ProcessTable.info(pid), info.uid == uid, !info.zombie else { return nil }
            let path = ProcessTable.executablePath(pid) ?? ""
            guard info.parent == supervisor || isShim(path, supervisor: supervisor) else { return nil }
            return Entry(pid: pid, parent: info.parent, group: getpgid(pid), started: info.started, path: path,
                         argv: ProcessTable.arguments(pid, buffer: &buffer)?.argv ?? [])
        }
    }
}
