import Combine
import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
import AppTranscript
@testable import AppUI

/// The cloud and Realtime traffic of one reply, taken from the requests and packets that leave the Mac.
private struct ReplyTraffic {
    var webWrites = 0, webBytes = 0, snapshotWrites = 0, snapshotBytes = 0, packets = 0, packetBytes = 0
    var summary: String {
        "db writes \(webWrites + snapshotWrites) (text \(webWrites), \(webBytes) B; snapshot \(snapshotWrites), \(snapshotBytes) B), live packets \(packets), \(packetBytes) B"
    }
}

@MainActor private final class LiveTextBench {
    static let owner = "11111111-1111-1111-1111-111111111111", phone = UUID().uuidString.lowercased()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-live-" + UUID().uuidString)
    let model: WorkspaceModel, host: MobileRemoteHost, chat: Chat
    let device = UUID().uuidString.lowercased()
    let recorder = PushRecorder()
    let hostName = UUID().uuidString.lowercased() + ".invalid"
    let socket = ScriptedRemoteSocket()
    let channel: RemoteRealtime

    /// `livePhone`: whether the present phone takes live packets; nil for no phone.
    init(livePhone: Bool?, open: Bool = true) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
        let project = Project(path: folder.path)
        chat = Chat(session: .init(connection: .appClaude, nativeID: "native"), projectID: project.id, title: "Work", model: "claude")
        model.state.projects = [project]; model.state.chats = [chat]
        if open {
            model.chatID = chat.id
            // The history of an ordinary chat, which every snapshot of this chat repeats.
            model.items = (0..<19).map { TranscriptItem(id: "old\($0)", kind: $0 % 2 == 0 ? "user" : "assistant", text: String(repeating: "Earlier text. ", count: 100)) }
        }
        // The model's own host: the agent's events reach only this one.
        host = model.mobileRemote
        let api = try pushAPI(recorder, host: hostName), socket = socket
        channel = RemoteRealtime(role: "mac", device: device, credentials: {
            RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: Self.owner, token: "test")
        }, ready: {}, factory: { _ in socket }, monitorNetwork: false)
        host.attachForTesting(model: model, api: api, device: device, overviewReady: true, realtime: channel)
        channel.start()
        try await wait { self.channel.canSendPackets }
        await receive(.started(turn: "t1"))
        try await host.publishCurrentNow()
        if let livePhone { try await present(live: livePhone) }
    }
    func close() {
        channel.stop(); PushURLProtocol.registry.set(hostName, nil)
        try? FileManager.default.removeItem(at: folder)
    }
    func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate())
    }
    func present(live: Bool) async throws {
        var meta = ["role": "phone", "device": Self.phone, "phx_ref": UUID().uuidString]
        if live { meta["live"] = "1" }
        try socket.push(event: "presence_state", payload: ["phone:" + Self.phone: ["metas": [meta]]], topic: "realtime:remote:" + Self.owner)
        try await wait { self.channel.presence.livePhones == (live ? [Self.phone] : []) && self.channel.presence.phones == [Self.phone] }
        if live { try await watch() }
    }
    func watch() async throws {
        let before = livePackets.count
        try socket.push(event: "broadcast", payload: ["event": "live", "payload": ["kind": "watch", "phone": Self.phone, "device": device, "chat": chat.id]],
                        topic: "realtime:dictation:" + Self.owner)
        // The Mac always answers, so the phone knows that the channel works.
        try await wait { self.livePackets.count > before }
    }
    func receive(_ payload: AgentEvent.Payload) async { await model.receive(.init(session: chat.nativeSession, payload: payload), from: .appClaude) }
    var livePackets: [[String: String]] {
        socket.sent.compactMap { value in
            let payload = value["payload"] as? [String: Any]
            return payload?["event"] as? String == "live" ? payload?["payload"] as? [String: String] : nil
        // The load of the Mac follows its own clock.
        }.filter { $0["kind"] != RemoteHostLoad.packetKind }
    }
    var requests: [(url: String, body: Data)] { recorder.lock.withLock { recorder.requests.map { ($0.url, $0.body ?? Data()) } } }
    /// What the cloud holds for the chat after all writes so far.
    func cloudText(_ message: String) throws -> String? {
        var text: String?
        for request in requests where request.url.hasSuffix("put_remote_web_chat") {
            let body = try JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            for row in body["messages"] as! [[String: Any]] where row["id"] as? String == message { text = row["text"] as? String }
            if let keep = body["keep"] as? [String], !keep.contains(message) { text = nil }
        }
        return text
    }
    /// Text of the message's newest run, put together as a phone does.
    func liveText(_ message: String) -> String {
        let packets = livePackets.filter { $0["message"] == message }
        guard let run = packets.compactMap({ $0["run"].flatMap(Int.init) }).max() else { return "" }
        return packets.filter { $0["run"] == String(run) }.sorted { Int($0["at"]!)! < Int($1["at"]!)! }.map { $0["text"]! }.joined()
    }
    /// Streams `text` at 300 characters per second with the app's cadence: live packets every 0.3 s, a publication every second.
    func reply(_ id: String, _ text: String) async throws -> ReplyTraffic {
        let requestsBefore = requests.count, packetsBefore = livePackets.count
        var rest = Substring(text), tick = 0
        while !rest.isEmpty {
            await receive(.delta(turn: "t1", item: id, text: String(rest.prefix(30)))); rest = rest.dropFirst(30); tick += 1
            if tick % 3 == 0 { try await host.sendLive() }
            if tick % 10 == 0 { model.transcript.flush(); try await host.publishCurrentNow() }
        }
        var item = TranscriptItem(id: id, kind: "assistant", text: text); item.turnID = "t1"
        await receive(.item(item))
        try await host.sendLive()
        try await host.publishCurrentNow()
        var traffic = ReplyTraffic()
        for request in requests.dropFirst(requestsBefore) {
            if request.url.hasSuffix("put_remote_web_chat") { traffic.webWrites += 1; traffic.webBytes += request.body.count }
            if request.url.hasSuffix("patch_remote_snapshot") { traffic.snapshotWrites += 1; traffic.snapshotBytes += request.body.count }
        }
        for packet in livePackets.dropFirst(packetsBefore) {
            traffic.packets += 1; traffic.packetBytes += try JSONSerialization.data(withJSONObject: packet).count
        }
        return traffic
    }
}

@Test @MainActor func aStreamedReplyIsWrittenToTheCloudOnceWhenThePhoneTakesLiveText() async throws {
    let short = String(repeating: "Короткий ответ 👍. ", count: 33), long = String(repeating: "Длинный ответ с **разметкой** и текстом. ", count: 450)
    for (name, text) in [("short", short), ("long", long)] {
        let stored = try await LiveTextBench(livePhone: false), live = try await LiveTextBench(livePhone: true)
        defer { stored.close(); live.close() }
        let before = try await stored.reply("m", text), after = try await live.reply("m", text)
        print("[remote-live] \(name) reply, \(text.count) characters, \(text.utf8.count) B, through the database: \(before.summary)")
        print("[remote-live] \(name) reply, \(text.count) characters, \(text.utf8.count) B, live: \(after.summary)")
        // An older web client reads the growing text from the cloud, as before.
        #expect(before.packets == 0 && before.webWrites >= text.count / 300)
        #expect(after.webWrites == 1 && after.snapshotWrites == 1)
        #expect(after.packets <= text.count / 90 + 2)
        for bench in [stored, live] { #expect(try bench.cloudText("m")?.utf8.elementsEqual(text.utf8) == true) }
        #expect(live.liveText("m").utf8.elementsEqual(text.utf8))
        #expect(live.livePackets.last { $0["message"] == "m" }?["done"] == "1")
    }
}

@Test @MainActor func anUnfinishedReplyStaysReadableThroughAReconnectAnOlderClientAndACorrection() async throws {
    let bench = try await LiveTextBench(livePhone: true)
    defer { bench.close() }
    await bench.receive(.delta(turn: "t1", item: "m", text: "First "))
    try await bench.host.sendLive(); try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == nil && bench.liveText("m") == "First ")
    #expect(bench.host.lastPublishedSnapshot?.chats[0].messages.contains { $0.id == "m" } == false)

    // The phone comes back in the middle of the reply: it gets the text from the start as a new run.
    let run = bench.livePackets.last { $0["message"] == "m" }?["run"]
    await bench.receive(.delta(turn: "t1", item: "m", text: "second "))
    try await bench.watch()
    #expect(bench.liveText("m") == "First second " && bench.livePackets.last { $0["message"] == "m" }?["run"] != run)

    // An older client appears: the cloud gets the text now and with every publication.
    try await bench.present(live: false)
    await bench.receive(.delta(turn: "t1", item: "m", text: "third "))
    bench.model.transcript.flush(); try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == "First second third ")

    // Live again: the row of the unfinished message stays as it is, and is not deleted.
    try await bench.present(live: true)
    await bench.receive(.delta(turn: "t1", item: "m", text: "fourth"))
    bench.model.transcript.flush(); try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == "First second third ")

    // The final text differs from the streamed one: phones and the cloud get the final one.
    await bench.receive(.item(TranscriptItem(id: "m", kind: "assistant", text: "Corrected")))
    try await bench.host.sendLive(); try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == "Corrected" && bench.liveText("m") == "Corrected")
}

@Test @MainActor func onlyTextAddedToTheLiveReplyStaysOutOfTheCloud() async throws {
    let bench = try await LiveTextBench(livePhone: true)
    defer { bench.close() }
    let transcript = bench.model.transcript
    var skipped: [Bool] = []
    let changes = transcript.objectWillChange.sink { skipped.append(bench.host.transcriptOnlyExtendsLiveReply) }
    defer { changes.cancel() }
    func step(_ expected: [Bool], _ change: () async throws -> Void) async rethrows {
        transcript.flush(); skipped = []
        try await change()
        transcript.flush()
        #expect(skipped == expected)
    }
    func delta(_ item: String) async { await bench.receive(.delta(turn: "t1", item: item, text: "Text ")) }

    await step([false]) { await delta("m") }
    await step([true]) { await delta("m"); await delta("m") }
    // Another item, alone or together with the reply, is published.
    await step([false]) { transcript.enqueue(id: "old1", text: "x", turn: "t1") }
    await step([false]) { await delta("m"); transcript.enqueue(id: "old1", text: "x", turn: "t1") }
    var tool = TranscriptItem(id: "tool", kind: "activity", text: "Bash\nls"); tool.turnID = "t1"
    await step([false]) { transcript.merge(tool) }
    await step([false]) { transcript.replace(transcript.items.dropLast()) }
    // An older client reads the growing text from the cloud.
    try await bench.present(live: false)
    await step([false]) { await delta("m") }
    try await bench.present(live: true)
    await step([true]) { await delta("m") }
    // The end of the message, then of the turn.
    var final = TranscriptItem(id: "m", kind: "assistant", text: "Final"); final.turnID = "t1"
    skipped = []
    await bench.receive(.item(final))
    #expect(skipped.last == false)
}

@Test @MainActor func aReplyWithoutAFinalMessageReachesTheCloudWhenItsTurnEnds() async throws {
    let bench = try await LiveTextBench(livePhone: nil)
    defer { bench.close() }
    #expect(bench.host.keepsLiveTextLocal)
    await bench.receive(.delta(turn: "t1", item: "m", text: "Stopped here"))
    bench.model.transcript.flush(); try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == nil && bench.livePackets.isEmpty)
    // A lost connection ends the turn without any event of this chat.
    bench.model.runs[bench.chat.id] = nil
    try await bench.host.publishCurrentNow()
    #expect(try bench.cloudText("m") == "Stopped here")
}

@Test @MainActor func theCurrentActionGoesToTheOpenChatWithoutRewritingItInTheCloud() async throws {
    let bench = try await LiveTextBench(livePhone: true)
    defer { bench.close() }
    func act(_ id: String, _ text: String) async throws {
        var item = TranscriptItem(id: id, kind: "activity", text: text); item.turnID = "t1"
        await bench.receive(.item(item)); try await bench.host.sendLive(); try await bench.host.publishCurrentNow()
    }
    try await act("a1", "Bash\nnpm test")
    let writes = bench.requests.count
    try await act("a2", "Bash\nnpm run build"); try await act("a3", "Read\nfile.txt")
    #expect(bench.requests.count == writes)
    let action = try #require(bench.livePackets.last { $0["kind"] == "activity" })
    #expect(action["turn"] == "t1" && action["text"]?.contains("Read") == true && action["chat"] == bench.chat.id)
    // An older client reads the action from the cloud.
    try await bench.present(live: false); try await bench.host.publishCurrentNow()
    #expect(bench.host.lastPublishedSnapshot?.chats[0].activity == action["text"])
}

@Test @MainActor func theMacSendsLiveTextOnlyOfPublishedChatsThatAPresentPhoneShows() async throws {
    let bench = try await LiveTextBench(livePhone: nil)
    defer { bench.close() }
    func ask(_ packet: [String: String]) throws {
        try bench.socket.push(event: "broadcast", payload: ["event": "live", "payload": packet], topic: "realtime:dictation:" + LiveTextBench.owner)
    }
    let phone = LiveTextBench.phone
    try ask(["kind": "watch", "phone": phone, "device": bench.device, "chat": "unknown"])
    try ask(["kind": "watch", "phone": phone, "device": UUID().uuidString, "chat": bench.chat.id])
    try ask(["kind": "watch", "phone": "not an ID", "device": bench.device, "chat": bench.chat.id])
    // Named before the phone is present: nothing is sent until its Presence arrives.
    try ask(["kind": "watch", "phone": phone, "device": bench.device, "chat": bench.chat.id])
    await bench.receive(.delta(turn: "t1", item: "m", text: "Text"))
    try await bench.host.sendLive()
    #expect(bench.livePackets.isEmpty)
    let meta = ["role": "phone", "device": phone, "live": "1", "phx_ref": "1"]
    try bench.socket.push(event: "presence_state", payload: ["phone:" + phone: ["metas": [meta]]], topic: "realtime:remote:" + LiveTextBench.owner)
    try await bench.wait { bench.liveText("m") == "Text" }
    // The phone left the chat.
    try ask(["kind": "watch", "phone": phone, "device": "", "chat": ""])
    try await Task.sleep(for: .milliseconds(50))
    let sent = bench.livePackets.count
    await bench.receive(.delta(turn: "t1", item: "m", text: " more"))
    try await bench.host.sendLive()
    #expect(bench.livePackets.count == sent)
}
