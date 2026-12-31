import Foundation
import Darwin
import Testing
import TestSupport
@testable import AppCore

private let supervisor: Int32 = 500
private let names: Set<String> = ["gh", "git", "pgrep"]
private let start = Date(timeIntervalSince1970: 1_000)

private func command(_ pid: Int32, _ argv: [String], parent: Int32 = supervisor, group: Int32? = nil, at offset: TimeInterval = 1) -> MediatedCommandReaper.Entry {
    .init(pid: pid, parent: parent, group: group ?? pid, started: start.addingTimeInterval(offset), path: "/opt/homebrew/bin/" + (argv.first ?? ""), argv: argv)
}
private func shim(_ pid: Int32, _ argv: [String], name: String? = nil, session: Int32 = supervisor, at offset: TimeInterval = 0) -> MediatedCommandReaper.Entry {
    .init(pid: pid, parent: 600, group: 600, started: start.addingTimeInterval(offset),
          path: "/private/tmp/nono-tool-sandbox-\(session)-1798731717-2faa/shims/" + (name ?? argv[0]), argv: argv)
}
private func abandoned(_ table: [MediatedCommandReaper.Entry]) -> [Int32] {
    MediatedCommandReaper.abandoned(in: table, supervisor: supervisor, names: names).map(\.pid)
}

@Test(.tags(.critical)) func reaperSelectsOnlyMediatedCommandsWithoutALiveShim() {
    let watch = ["gh", "pr", "checks", "19", "--watch"]
    #expect(abandoned([command(10, watch)]) == [10])
    #expect(abandoned([command(10, watch), shim(20, watch)]) == [])
    // A shim of another session, another command or other arguments does not own it.
    #expect(abandoned([command(10, watch), shim(20, watch, session: 5001)]) == [10])
    #expect(abandoned([command(10, watch), shim(20, ["git", "fetch"])]) == [10])
    #expect(abandoned([command(10, watch), shim(20, ["gh", "pr", "checks", "20", "--watch"])]) == [10])
    // The same command started again: the leftover is older than the new shim.
    #expect(abandoned([command(10, watch, at: 1), shim(20, watch, at: 5), command(11, watch, at: 6)]) == [10])
    // nono inserted arguments; the shim's arguments could not be read.
    #expect(abandoned([command(10, ["git", "-c", "x=y", "push"]), shim(20, ["git", "push"])]) == [])
    #expect(abandoned([command(10, watch), shim(20, [], name: "gh")]) == [])
}

@Test(.tags(.critical)) func reaperNeverSelectsTheAgentOrProcessesOutsideTheSession() {
    #expect(abandoned([
        command(30, ["/opt/agy/agy", "--acp"]), command(31, ["gh", "x"], group: supervisor), // the agent, also with its own group; the worker's group
        command(32, ["gh", "x"], parent: 1), command(33, ["gh", "x"], parent: 501), // the user's own gh; another session's
        command(34, []) // unreadable arguments
    ]) == [])
}

@Test(.tags(.critical)) func reaperStopsTheAbandonedCommandAndNothingElse() async throws {
    func sleeper(_ group: String) -> String { "subprocess.Popen(['pgrep', '60'], executable='/bin/sleep', \(group)).pid" }
    let supervisor = Process(), output = Pipe()
    supervisor.executableURL = URL(fileURLWithPath: fixturePython)
    supervisor.arguments = ["-I", "-c", "import subprocess, time\nprint(\(sleeper("start_new_session=True")), \(sleeper("start_new_session=False")), flush=True)\ntime.sleep(60)"]
    supervisor.standardOutput = output
    try supervisor.run()
    // The same command outside the session.
    let outside = Process()
    outside.executableURL = URL(fileURLWithPath: "/bin/sleep"); outside.arguments = ["60"]
    try outside.run()
    let pids = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
    defer { for pid in pids + [supervisor.processIdentifier, outside.processIdentifier] { kill(pid, SIGKILL) } }
    try #require(pids.count == 2)

    let none = await MediatedCommandReaper.stopAbandoned(supervisor: supervisor.processIdentifier, names: ["gh"], confirmAfter: .milliseconds(20))
    #expect(none.isEmpty)
    let stopped = await MediatedCommandReaper.stopAbandoned(supervisor: supervisor.processIdentifier, names: ["pgrep"], confirmAfter: .milliseconds(20))
    #expect(stopped == [pids[0]])
    func gone(_ pid: Int32) -> Bool { ProcessTable.info(pid)?.zombie ?? true }
    for _ in 0..<200 where !gone(pids[0]) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(gone(pids[0]))
    #expect(!gone(pids[1]) && supervisor.isRunning && outside.isRunning)
}
