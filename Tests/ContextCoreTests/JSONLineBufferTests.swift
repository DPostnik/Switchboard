@testable import CodexAdapter
import Foundation
import Testing
@testable import ContextCore

@Test func fragmentedLargeHistoryIsScannedInLinearTime() throws {
    var buffer = JSONLineBuffer()
    let chunk = Data(repeating: 120, count: 1024)
    let started = ContinuousClock.now
    for _ in 0..<8192 { #expect(buffer.append(chunk).isEmpty) }
    let lines = buffer.append(Data("\nnext\npartial".utf8))
    #expect(lines == [.complete(Data(repeating: 120, count: 8 * 1024 * 1024)), .complete(Data("next".utf8))])
    #expect(buffer.append(Data(" reply\n".utf8)) == [.complete(Data("partial reply".utf8))])
    // Generous bound: the former full-buffer rescans take minutes for this input.
    #expect(started.duration(to: .now) < .seconds(5))
}

@Test func lineBufferHandlesSlicesEmptyLinesAndSplitUnicode() throws {
    var buffer = JSONLineBuffer()
    let bytes = Data("xxПривет ✅\n\nlast\n".utf8).dropFirst(2)
    var lines: [JSONLineBuffer.Line] = []
    for index in bytes.indices { lines += buffer.append(bytes[index...index]) }
    #expect(lines == [.complete(Data("Привет ✅".utf8)), .complete(Data()), .complete(Data("last".utf8))])
    #expect(buffer.append(Data()).isEmpty)
}

@Test func oversizedLinesAreSkippedAcrossChunksKeepingOnlyTheirHead() throws {
    var buffer = JSONLineBuffer(maximumLineBytes: 4)
    #expect(buffer.append(Data("1234\n1234\n12".utf8)).count == 2)
    #expect(buffer.append(Data("345".utf8)).isEmpty)
    #expect(buffer.append(Data("67\nok\n".utf8)) == [.oversized(head: Data("12345".utf8), bytes: 7), .complete(Data("ok".utf8))])
    var single = JSONLineBuffer(maximumLineBytes: 4)
    #expect(single.append(Data("12345\nnext\n".utf8)) == [.oversized(head: Data("12345".utf8), bytes: 5), .complete(Data("next".utf8))])
    var long = JSONLineBuffer(maximumLineBytes: 4)
    let body = Data(repeating: 120, count: JSONLineBuffer.headBytes + 10)
    #expect(long.append(body + Data(repeating: 120, count: 10) + Data("\n".utf8))
        == [.oversized(head: Data(repeating: 120, count: JSONLineBuffer.headBytes), bytes: JSONLineBuffer.headBytes + 20)])
}

@Test func oversizedLineHeadReadsOnlyTheEnvelope() throws {
    func head(_ text: String) -> OversizedLineHead { OversizedLineHead(Data(text.utf8)) }
    #expect(head(#"{"id":"7","result":{"data":"xx"#) == .init(id: .string("7")))
    #expect(head(#"{"id":12,"method":"item/tool/call","params":{"threadId":"t1","x":"#)
        == .init(id: .number(12), method: "item/tool/call", threadID: "t1"))
    #expect(head(#"{"method":"item/completed","params":{"item":{"text":"\"threadId\":\"fake\""#) == .init(method: "item/completed"))
    // A nested "id" is not a reply envelope.
    #expect(head(#"{"params":{"id":"7"},"method":"x"}"#) == .init())
    #expect(head("xxxx") == .init())
}

@Test func strictLineBufferScansFragmentedLinesAndEnforcesExactLimit() throws {
    var buffer = JSONLineBuffer(maximumLineBytes: 4)
    #expect(try buffer.appendStrict(Data("12".utf8)).isEmpty)
    #expect(try buffer.appendStrict(Data("34\nok\n".utf8)) == [Data("1234".utf8), Data("ok".utf8)])
    #expect(throws: JSONLineBuffer.Failure.lineTooLarge) {
        _ = try buffer.appendStrict(Data("12345".utf8))
    }

    var large = JSONLineBuffer(maximumLineBytes: 4 * 1024 * 1024)
    let chunk = Data(repeating: 97, count: 1024)
    let started = ContinuousClock.now
    for _ in 0..<1024 { #expect(try large.appendStrict(chunk).isEmpty) }
    let lines = try large.appendStrict(Data("\n".utf8))
    #expect(lines == [Data(repeating: 97, count: 1024 * 1024)])
    #expect(started.duration(to: .now) < .seconds(5))
}

@Test func codexDeltaCoalescerMergesMatchingKeysAndFlushesBeforeNonDelta() {
    func delta(_ method: String, thread: String, turn: String, item: String, text: String, extra: [String: JSONValue] = [:]) -> JSONValue {
        var params: [String: JSONValue] = [
            "threadId": .string(thread), "turnId": .string(turn), "itemId": .string(item), "delta": .string(text)
        ]
        for (k, v) in extra { params[k] = v }
        return .object(["method": .string(method), "params": .object(params)])
    }
    var coalescer = CodexDeltaCoalescer()
    var emitted: [JSONValue] = []
    func push(_ msg: JSONValue) {
        if let ready = coalescer.push(msg) { emitted.append(contentsOf: ready) }
    }

    // Same (thread, turn, item, kind) coalesces.
    push(delta("item/agentMessage/delta", thread: "t1", turn: "u1", item: "i1", text: "Hel"))
    push(delta("item/agentMessage/delta", thread: "t1", turn: "u1", item: "i1", text: "lo "))
    push(delta("item/agentMessage/delta", thread: "t1", turn: "u1", item: "i1", text: "world"))
    #expect(emitted.isEmpty)

    // Different item flushes previous delta first.
    push(delta("item/agentMessage/delta", thread: "t1", turn: "u1", item: "i2", text: "next"))
    #expect(emitted.count == 1)
    #expect(emitted[0]["params"]["itemId"].string == "i1")
    #expect(emitted[0]["params"]["delta"].string == "Hello world")

    // Reasoning summaryIndex separates keys.
    push(delta("item/reasoning/summaryTextDelta", thread: "t1", turn: "u1", item: "r1", text: "a", extra: ["summaryIndex": .number(0)]))
    push(delta("item/reasoning/summaryTextDelta", thread: "t1", turn: "u1", item: "r1", text: "b", extra: ["summaryIndex": .number(0)]))
    push(delta("item/reasoning/summaryTextDelta", thread: "t1", turn: "u1", item: "r1", text: "c", extra: ["summaryIndex": .number(1)]))
    #expect(emitted.count == 3)
    #expect(emitted[1]["params"]["delta"].string == "next")
    #expect(emitted[2]["params"]["delta"].string == "ab")
    #expect(emitted[2]["params"]["summaryIndex"].int == 0)

    // Non-delta flushes pending delta strictly before itself.
    let completed: JSONValue = .object(["method": .string("item/completed"), "params": .object(["threadId": .string("t1")])])
    push(completed)
    #expect(emitted.count == 5)
    #expect(emitted[3]["params"]["delta"].string == "c")
    #expect(emitted[4]["method"].string == "item/completed")

    // EOF / chunk-end flush.
    push(delta("item/commandExecution/outputDelta", thread: "t1", turn: "u1", item: "c1", text: "out1"))
    push(delta("item/commandExecution/outputDelta", thread: "t1", turn: "u1", item: "c1", text: "\nout2"))
    #expect(emitted.count == 5)
    if let tail = coalescer.flush() { emitted.append(tail) }
    #expect(emitted.count == 6)
    #expect(emitted[5]["params"]["delta"].string == "out1\nout2")
    #expect(coalescer.flush() == nil)
}

@Test func codexSubagentTrackerChildToParentIndexTracksLifecycle() {
    var tracker = CodexSubagentTracker()
    let now = Date(timeIntervalSince1970: 1_000)
    let spawn: JSONValue = .object([
        "method": .string("item/started"),
        "params": .object([
            "threadId": .string("parent-1"),
            "item": .object([
                "type": .string("subAgentActivity"),
                "agentThreadId": .string("child-1"),
                "agentPath": .string("researcher"),
                "kind": .string("started"),
            ]),
        ]),
    ])
    #expect(tracker.receive(spawn, now: now) != nil)

    // Child delta resolves in O(1) via childToParent.
    let childDelta: JSONValue = .object([
        "method": .string("item/agentMessage/delta"),
        "params": .object(["threadId": .string("child-1"), "turnId": .string("t1"), "itemId": .string("m1"), "delta": .string("hi")]),
    ])
    let stepEvent = tracker.receive(childDelta, now: now)
    #expect(stepEvent?.session?.nativeID == "parent-1")

    // Complete child, then start a new parent turn to prune completed children.
    let done: JSONValue = .object([
        "method": .string("turn/completed"),
        "params": .object(["threadId": .string("child-1"), "turn": .object(["status": .string("completed")])]),
    ])
    #expect(tracker.receive(done, now: now) != nil)
    let parentTurn: JSONValue = .object(["method": .string("turn/started"), "params": .object(["threadId": .string("parent-1")])])
    #expect(tracker.receive(parentTurn, now: now) != nil)
    // Pruned child is no longer routed.
    #expect(tracker.receive(childDelta, now: now) == nil)
}
