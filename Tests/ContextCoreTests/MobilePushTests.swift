import Foundation
import Testing
@testable import ContextCore

private let pushMac = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

@Test func pushMarkerRoundTripsThroughJSON() throws {
    let markers = [
        PushMarker(kind: .action, device: pushMac.uppercased(), chat: "chat-1", event: "11111111-2222-3333-4444-555555555555"),
        PushMarker(kind: .turn, device: pushMac, chat: "чат", event: "turn:чат:t1"),
        PushMarker(kind: .attention, device: pushMac, chat: "c", event: "attention:x"),
        PushMarker(kind: .test, device: pushMac),
        PushMarker(kind: .withdraw, device: pushMac, withdrawn: ["a", "b"], withdrawnChats: ["c"], badge: 3),
    ]
    for marker in markers {
        #expect(marker.device == pushMac)
        let data = try JSONSerialization.data(withJSONObject: [PushMarker.key: marker.dictionary, "aps": ["alert": "x"]])
        let userInfo = try #require(try JSONSerialization.jsonObject(with: data) as? [AnyHashable: Any])
        #expect(PushMarker(userInfo: userInfo) == marker)
        #expect(PushMarker(userInfo: [PushMarker.key: marker.dictionary]) == marker)
    }
    #expect(PushMarker(kind: .test, device: pushMac).dictionary.keys.sorted() == ["d", "k"])
}

@Test func pushMarkerRejectsHostileInput() throws {
    let valid: [String: Any] = ["k": "action", "d": pushMac, "c": "chat", "i": "event"]
    #expect(PushMarker(userInfo: ["sb": valid]) != nil)
    func with(_ changes: [String: Any?]) -> [AnyHashable: Any] {
        var value = valid
        for (key, item) in changes { value[key] = item }
        return ["sb": value]
    }
    let long = String(repeating: "я", count: 257)
    let hostile: [[AnyHashable: Any]] = [
        [:], ["sb": "text"], ["sb": [valid]], ["sb": NSNull()], ["other": valid],
        with(["k": "delete"]), with(["k": nil]), with(["k": 1]),
        with(["d": nil]), with(["d": "mac"]), with(["d": 5]), with(["d": "{" + pushMac + "}"]), with(["d": pushMac + "0"]),
        with(["c": 7]), with(["c": ""]), with(["c": "a\nb"]), with(["c": "a\u{0}b"]), with(["c": long]), with(["c": nil]),
        with(["i": ["x"]]), with(["i": nil]), with(["i": "a\u{2028}b"]),
        with(["w": ["x"]]), with(["wc": ["x"]]),
        with(["n": true]), with(["n": -1]), with(["n": 1.5]), with(["n": "2"]), with(["n": 10_000]),
        ["sb": ["k": "withdraw", "d": pushMac]],
        ["sb": ["k": "withdraw", "d": pushMac, "w": []]],
        ["sb": ["k": "withdraw", "d": pushMac, "w": "x"]],
        ["sb": ["k": "withdraw", "d": pushMac, "w": ["x", 1]]],
        ["sb": ["k": "withdraw", "d": pushMac, "w": Array(repeating: "x", count: 65)]],
        ["sb": ["k": "withdraw", "d": pushMac, "wc": [""]]],
        ["sb": ["k": "test", "d": pushMac, "w": ["x"]]],
    ]
    for userInfo in hostile { #expect(PushMarker(userInfo: userInfo) == nil, "\(userInfo)") }
    // Bounds hold exactly at the limits.
    #expect(PushMarker(userInfo: ["sb": ["k": "withdraw", "d": pushMac, "w": Array(repeating: "x", count: 64), "n": 9999]])?.badge == 9999)
    #expect(PushMarker(userInfo: with(["c": String(repeating: "я", count: 256)])) != nil)
    #expect(PushMarker(userInfo: with(["n": 0]))?.badge == 0)
}

@Test func pushMarkerWithdrawalMatchesEventsAndTurnChats() {
    let action = PushMarker(kind: .action, device: pushMac, chat: "c1", event: "e1")
    let turn = PushMarker(kind: .turn, device: pushMac, chat: "c1", event: "turn:c1:t")
    let byEvent = PushMarker(kind: .withdraw, device: pushMac, withdrawn: ["e1"])
    let byChat = PushMarker(kind: .withdraw, device: pushMac, withdrawnChats: ["c1"])
    #expect(action.isWithdrawn(by: byEvent))
    #expect(!turn.isWithdrawn(by: byEvent))
    #expect(turn.isWithdrawn(by: byChat))
    #expect(!action.isWithdrawn(by: byChat))
    #expect(!action.isWithdrawn(by: PushMarker(kind: .withdraw, device: "cccccccc-cccc-cccc-cccc-cccccccccccc", withdrawn: ["e1"])))
    #expect(!action.isWithdrawn(by: action))
    #expect(!byEvent.isWithdrawn(by: byEvent))
}
