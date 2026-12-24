import Foundation
@testable import ContextCore

/// A Realtime server for one connection: it accepts joins and heartbeats and keeps what the client sent.
@MainActor package final class ScriptedRemoteSocket: RemoteSocket {
    package init() {}
    package var sent: [[String: Any]] = []
    package var incoming: [String] = []
    package var receiver: CheckedContinuation<String, Error>?
    package var closed = false
    package var acknowledgeJoin = true
    package var acknowledgeHeartbeat = true
    package var topic = ""
    package var join = ""
    package func send(_ text: String) async throws {
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        sent.append(value)
        if value["event"] as? String == "phx_join" {
            topic = value["topic"] as! String; join = value["ref"] as! String
            if acknowledgeJoin {
                try push(event: "phx_reply", payload: ["status": "ok"], reference: join)
                try push(event: "system", payload: ["status":"ok","extension":"system"])
            }
        }
        if value["event"] as? String == "heartbeat", acknowledgeHeartbeat {
            try push(event: "phx_reply", payload: ["status": "ok"], reference: value["ref"] as? String, topic: "phoenix")
        }
    }
    package func receive() async throws -> String {
        if closed { throw URLError(.networkConnectionLost) }
        if !incoming.isEmpty { return incoming.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    package func close() {
        closed = true
        let waiting = receiver; receiver = nil
        waiting?.resume(throwing: URLError(.networkConnectionLost))
    }
    package func push(event: String, payload: [String: Any], reference: String? = nil, topic: String? = nil) throws {
        var value: [String: Any] = ["topic": topic ?? self.topic, "event": event, "payload": payload]
        if let reference { value["ref"] = reference }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        if let receiver { self.receiver = nil; receiver.resume(returning: text) }
        else { incoming.append(text) }
    }
}
