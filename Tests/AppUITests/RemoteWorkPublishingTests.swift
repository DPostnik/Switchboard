import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
import AppTranscript
@testable import AppUI

@MainActor private final class RemoteWorkBench {
    static let owner = "11111111-1111-1111-1111-111111111111"
    static let phone = UUID().uuidString.lowercased()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-work-" + UUID().uuidString)
    let model: WorkspaceModel
    let host: MobileRemoteHost
    let chat: Chat
    let device = UUID().uuidString.lowercased()
    let recorder = PushRecorder()
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    let socket = ScriptedRemoteSocket()
    let channel: RemoteRealtime

    init() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
        let project = Project(path: folder.path)
        chat = Chat(session: .init(connection: .appClaude, nativeID: "native"), projectID: project.id, title: "Work", model: "claude")
        model.state.projects = [project]
        model.state.chats = [chat]
        model.chatID = chat.id
        model.items = [
            TranscriptItem(id: "u1", kind: "user", text: "Run tests and audit files"),
            TranscriptItem(id: "a1", kind: "assistant", text: "Starting sub-agent and background test runner."),
        ]
        host = model.mobileRemote
        let api = try pushAPI(recorder, host: hostName)
        let socket = socket
        channel = RemoteRealtime(role: "mac", device: device, credentials: {
            RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: Self.owner, token: "test")
        }, ready: {}, factory: { _ in socket }, monitorNetwork: false)
        host.attachForTesting(model: model, api: api, device: device, overviewReady: true, realtime: channel)
        channel.start()
        try await wait { self.channel.canSendPackets }
        try await host.publishCurrentNow()
        try await presentLivePhone()
    }

    func close() {
        channel.stop()
        PushURLProtocol.registry.set(hostName, nil)
        try? FileManager.default.removeItem(at: folder)
    }

    func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate())
    }

    func presentLivePhone() async throws {
        let meta = ["role": "phone", "device": Self.phone, "phx_ref": UUID().uuidString, "live": "1"]
        try socket.push(event: "presence_state", payload: ["phone:" + Self.phone: ["metas": [meta]]], topic: "realtime:remote:" + Self.owner)
        try await wait { self.channel.presence.livePhones == [Self.phone] }
        try await watch()
    }

    func watch() async throws {
        let before = livePackets.count
        try socket.push(event: "broadcast", payload: ["event": "live", "payload": ["kind": "watch", "phone": Self.phone, "device": device, "chat": chat.id]],
                        topic: "realtime:dictation:" + Self.owner)
        try await wait { self.livePackets.count > before }
    }

    func requestDetail(req: String, target: String, id: String) async throws -> [String: String]? {
        let before = livePackets.count
        try socket.push(event: "broadcast", payload: ["event": "live", "payload": [
            "kind": "work_detail", "phone": Self.phone, "device": device, "chat": chat.id, "req": req, "target": target, "id": id,
        ]], topic: "realtime:dictation:" + Self.owner)
        try await wait { self.livePackets.count > before }
        return livePackets.dropFirst(before).first { $0["kind"] == "work_detail" && $0["req"] == req }
    }

    var livePackets: [[String: String]] {
        socket.sent.compactMap { value in
            let payload = value["payload"] as? [String: Any]
            return payload?["event"] as? String == "live" ? payload?["payload"] as? [String: String] : nil
        }
    }

    var snapshotRequests: [(url: String, body: Data)] {
        recorder.lock.withLock {
            recorder.requests
                .filter { $0.url.hasSuffix("patch_remote_snapshot") }
                .map { ($0.url, $0.body ?? Data()) }
        }
    }
}

@Test @MainActor func workProgressStreamsOverLiveChannelWithoutExtraDatabaseWrites() async throws {
    let bench = try await RemoteWorkBench()
    defer { bench.close() }

    let baselineBytes = try JSONEncoder().encode(bench.host.lastPublishedSnapshot).count
    let writesBefore = bench.snapshotRequests.count
    let now = Date()

    // Start one sub-agent and one background task -> 1 DB write on status appearance.
    var sub = AgentSubagent(
        id: "sub-1", title: "Audit snapshot layer", type: "research",
        prompt: "Check snapshot diffing and live packets.", background: false, depth: 1,
        status: .running, activity: "Reading MobileRemote.swift", startedAt: now, toolUses: 1, tokens: 400,
        steps: [AgentSubagent.Step(id: "st1", kind: .text, text: "Inspecting MobileRemote.swift")],
        pendingTools: [.init(id: "t1", name: "Read")]
    )
    var task = AgentBackgroundTask(
        id: "task-1", kind: .shell, title: "Run Swift tests", command: "swift test --filter RemoteWork",
        status: .running, activity: "Compiling…", startedAt: now
    )
    bench.model.activity.replaceSubagents([bench.chat.id: [sub]])
    bench.model.activity.replaceBackgroundTasks([bench.chat.id: [task]])
    try await bench.host.publishCurrentNow()
    try await bench.host.sendLive()

    let withWorkBytes = try JSONEncoder().encode(bench.host.lastPublishedSnapshot).count
    let writesAfterStart = bench.snapshotRequests.count
    #expect(writesAfterStart == writesBefore + 1)
    #expect(withWorkBytes - baselineBytes < 1200)
    print("[remote-work] snapshot bytes baseline=\(baselineBytes) B, with 1 sub-agent + 1 task=\(withWorkBytes) B (delta=+\(withWorkBytes - baselineBytes) B)")

    // 10 frequent progress updates (activity/toolUses/tokens/pendingTools): 0 DB writes, live packets carry every update.
    let liveBefore = bench.livePackets.filter { $0["kind"] == "work" }.count
    for step in 2...11 {
        sub.activity = "Reading file \(step).swift"
        sub.toolUses = step
        sub.tokens = step * 500
        sub.pendingTools = [.init(id: "p\(step)", name: "Read")]
        task.activity = "Running test \(step)/20"
        bench.model.activity.replaceSubagents([bench.chat.id: [sub]])
        bench.model.activity.replaceBackgroundTasks([bench.chat.id: [task]])
        try await bench.host.publishCurrentNow()
        try await bench.host.sendLive()
    }
    let writesAfterProgress = bench.snapshotRequests.count
    let liveAfterProgress = bench.livePackets.filter { $0["kind"] == "work" }.count
    #expect(writesAfterProgress == writesAfterStart)
    #expect(liveAfterProgress - liveBefore == 10)
    print("[remote-work] 10 progress ticks -> db writes=\(writesAfterProgress - writesAfterStart), live work packets=\(liveAfterProgress - liveBefore)")

    // Status change (running -> completed) triggers 1 DB write.
    sub.status = .completed
    sub.endedAt = now.addingTimeInterval(25)
    sub.report = "All checks passed."
    bench.model.activity.replaceSubagents([bench.chat.id: [sub]])
    try await bench.host.publishCurrentNow()
    #expect(bench.snapshotRequests.count == writesAfterProgress + 1)
    #expect(bench.host.lastPublishedSnapshot?.chats.first?.subagents?.first?.status == "completed")

    // Reconnect (`watch`) resends current live work immediately.
    let workCountBeforeWatch = bench.livePackets.filter { $0["kind"] == "work" }.count
    try await bench.watch()
    try await bench.wait { bench.livePackets.filter { $0["kind"] == "work" }.count > workCountBeforeWatch }

    // On-demand `work_detail` returns sub-agent transcript and `notFound` for missing IDs.
    let detailPacket = try await bench.requestDetail(req: "req-1", target: "subagent", id: "sub-1")
    #expect(detailPacket != nil)
    let decoded = try JSONDecoder().decode(RemoteWorkDetail.self, from: Data((detailPacket?["data"] ?? "{}").utf8))
    #expect(decoded.prompt == "Check snapshot diffing and live packets.")
    #expect(decoded.report == "All checks passed.")
    #expect(decoded.steps?.count == 1)

    let missingPacket = try await bench.requestDetail(req: "req-2", target: "subagent", id: "does-not-exist")
    let missing = try JSONDecoder().decode(RemoteWorkDetail.self, from: Data((missingPacket?["data"] ?? "{}").utf8))
    #expect(missing.notFound == true)
}

@Test @MainActor func skillsListIsAnsweredOverTheLiveChannelForSharedProjectsOnly() async throws {
    let bench = try await RemoteWorkBench()
    defer { bench.close() }
    let skill = bench.folder.appendingPathComponent(".claude/skills/remote-demo")
    try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
    try Data("---\nname: remote-demo\ndescription: Demo\n---\n".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
    let writes = bench.snapshotRequests.count
    func ask(_ req: String, project: String, agent: String? = nil, device: String? = nil) throws {
        var packet = ["kind": "skills_list", "phone": RemoteWorkBench.phone, "device": device ?? bench.device, "project": project, "req": req]
        packet["agent"] = agent
        try bench.socket.push(event: "broadcast", payload: ["event": "live", "payload": packet], topic: "realtime:dictation:" + RemoteWorkBench.owner)
    }
    func reply(_ req: String) -> [String: String]? { bench.livePackets.first { $0["kind"] == "skills_list" && $0["req"] == req } }

    let project = bench.chat.projectID.uuidString
    try ask("foreign", project: UUID().uuidString)
    try ask("device", project: project, device: UUID().uuidString)
    try ask(String(repeating: "r", count: 65), project: project)
    try ask("claude", project: project.lowercased(), agent: "claude")
    try ask("codex", project: project, agent: "codex")
    try ask("none", project: project)
    try await bench.wait { reply("claude") != nil && reply("codex") != nil && reply("none") != nil }

    let claude = try #require(reply("claude"))
    #expect(claude["phone"] == RemoteWorkBench.phone && claude["device"] == bench.device && claude["project"] == project.lowercased() && claude["agent"] == "claude")
    func invocation(_ packet: [String: String]?) throws -> String? {
        let list = try JSONDecoder().decode(RemoteSkillsList.self, from: Data(try #require(packet?["data"]).utf8))
        return list.skills.first { $0.invocation.contains("remote-demo") }?.invocation
    }
    #expect(try invocation(claude) == "/project:remote-demo ")
    #expect(try invocation(reply("codex")) == "$remote-demo ")
    #expect(try invocation(reply("none")) == "/project:remote-demo ")
    #expect(bench.livePackets.filter { $0["kind"] == "skills_list" }.count == 3)
    #expect(bench.snapshotRequests.count == writes)
}

@Test @MainActor func phonesOpenACodingWorkerAndHearWhyTheMacLeaves() async throws {
    let bench = try await RemoteWorkBench()
    defer { bench.close() }
    bench.model.state.chats[0].beginCodingWorker(CodingWorkerState(id: "w", goal: "Fix", model: "m", effort: "high", maxTurns: 9, timeoutSeconds: 60))
    bench.model.items.append(TranscriptItem(id: "no", kind: "refusal", text: "Declined"))
    try await bench.host.publishCurrentNow()
    #expect(bench.host.lastPublishedSnapshot?.chats.first?.messages.last?.role == "refusal")
    // The cloud table refuses any other role.
    let uploads = bench.recorder.lock.withLock { bench.recorder.requests.compactMap { $0.body.map { String(decoding: $0, as: UTF8.self) } }.filter { $0.contains("Declined") && $0.contains("\"seq\"") } }
    #expect(!uploads.isEmpty && uploads.allSatisfy { !$0.contains("\"role\":\"refusal\"") })

    let reply = try #require(try await bench.requestDetail(req: "r", target: "coding_worker", id: "w"))
    #expect(try JSONDecoder().decode(RemoteWorkDetail.self, from: Data(try #require(reply["data"]).utf8)).prompt == "Fix")

    func reasons() -> [String?] { bench.livePackets.filter { $0["kind"] == "host_status" }.map { $0["reason"] } }
    bench.host.systemWillSleep()
    try await bench.wait { bench.channel.state == .stopped }
    #expect(reasons() == ["sleep"])
    await bench.host.disable()
    #expect(reasons() == ["sleep"], "A closed channel carries nothing")
}
