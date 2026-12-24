import Foundation
import Testing
@testable import ContextCore

private struct LiveTextFixture: Decodable {
    let deltas: [String], text: String, packets: [[String: String]]
}

@Test func liveReplyCutsTheTextAsTheWebExpects() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/live-text.json")
    let fixture = try JSONDecoder().decode(LiveTextFixture.self, from: Data(contentsOf: file))
    var reply = RemoteLiveReply(message: "m1", run: 7, text: ""), packets: [[String: String]] = []
    for (index, delta) in fixture.deltas.enumerated() {
        reply.append(delta)
        packets += reply.packets(finished: index == fixture.deltas.count - 1)
    }
    #expect(packets == fixture.packets)
    #expect(packets.map { $0["text"]! }.joined().utf8.elementsEqual(fixture.text.utf8))
    // Nothing new to send, then the whole text again for a phone that missed a part.
    #expect(reply.packets().isEmpty)
    reply.restart(run: 8, text: fixture.text)
    let again = reply.packets(finished: true)
    #expect(again == [["kind": "text", "message": "m1", "run": "8", "at": "0", "text": fixture.text, "done": "1"]])
    // The end is told even when all text was sent before.
    #expect(reply.packets(finished: true) == [["kind": "text", "message": "m1", "run": "8", "at": String(fixture.text.utf16.count), "text": "", "done": "1"]])
}

@Test func aLongLiveReplyIsSplitBetweenCharactersAndStopsAtTheCloudLimit() throws {
    // The packet limit falls between the two UTF-16 halves of an emoji.
    let text = String(repeating: "я", count: RemoteLiveReply.packetLimit - 1) + String(repeating: "👍", count: 20_000)
    var reply = RemoteLiveReply(message: "m", run: 1, text: text)
    let packets = reply.packets(finished: true)
    #expect(packets.count == 3 && packets.compactMap { $0["done"] } == ["1"] && packets.last?["done"] == "1")
    #expect(packets.allSatisfy { $0["text"]!.utf16.count <= RemoteLiveReply.packetLimit })
    #expect(packets.map { $0["text"]! }.joined() == text)
    var end = 0
    for packet in packets { #expect(packet["at"] == String(end)); end += packet["text"]!.utf16.count }
    // Realtime accepts 256 KB per message, also when every character is escaped.
    var control = RemoteLiveReply(message: "m", run: 1, text: String(repeating: "\u{1}", count: RemoteLiveReply.packetLimit))
    #expect(try JSONSerialization.data(withJSONObject: control.packets()[0]).count < 200 * 1024)

    var huge = RemoteLiveReply(message: "m", run: 1, text: String(repeating: "a", count: RemoteWebMessage.textLimit + 1))
    huge.append("more")
    let cut = huge.packets(finished: true)
    #expect(cut.reduce(0) { $0 + $1["text"]!.count } == RemoteWebMessage.textLimit)
    #expect(cut.allSatisfy { $0["done"] == nil })
}

@Test func aTextOverTheCloudLimitKeepsItsWholeCharactersFromTheStart() {
    let limit = RemoteWebMessage.textLimit
    func sent(_ reply: inout RemoteLiveReply) -> String {
        let packets = reply.packets(finished: true)
        #expect(packets.allSatisfy { $0["done"] == nil })
        return packets.map { $0["text"]! }.joined()
    }
    let head = String(repeating: "a", count: limit - 1)
    // The limit falls inside a surrogate pair, a joined emoji and a line break of two units.
    for character in ["👍", "👨‍👩‍👧", "\r\n", "e\u{301}"] {
        let text = head + character + "tail"
        var created = RemoteLiveReply(message: "m", run: 1, text: text)
        #expect(sent(&created) == head)
        created.append("more")
        #expect(created.packets(finished: true).isEmpty)
        var restarted = RemoteLiveReply(message: "m", run: 1, text: "")
        restarted.restart(run: 2, text: text)
        #expect(sent(&restarted) == head)
        // The same with the start already sent.
        var streamed = RemoteLiveReply(message: "m", run: 1, text: "")
        streamed.append(head)
        #expect(streamed.packets().map { $0["text"]! }.joined() == head)
        streamed.append(character)
        #expect(sent(&streamed).isEmpty)
    }
    // A text of exactly the limit is complete.
    var full = RemoteLiveReply(message: "m", run: 1, text: head + "b")
    #expect(full.packets(finished: true).last?["done"] == "1")
}
