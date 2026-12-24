/// One streamed message on its way to the phones that show its chat. Packets are not stored and may be lost or reordered,
/// so each one carries its place in the text: `at` counts UTF-16 units, as JavaScript does. `run` grows with every message and
/// every repeat from the start; a phone keeps only the newest run of a message. The web side is `Web/src/protocol/live.ts`.
public struct RemoteLiveReply: Sendable {
    /// UTF-16 units per packet. Realtime takes 256 KB per message, and an escaped unit needs at most 6 bytes.
    public static let packetLimit = 32_000
    public let message: String
    public private(set) var run: Int
    private var sent = 0
    private var pending: String
    /// The message is longer than the cloud keeps (`RemoteWebMessage.textLimit`); the rest is not streamed either.
    private var truncated = false

    public init(message: String, run: Int, text: String) {
        self.message = message; self.run = run; pending = text
        truncate()
    }
    public mutating func append(_ text: String) {
        guard !truncated else { return }
        pending += text
        truncate()
    }
    /// Keeps whole characters within the limit, counted in UTF-16 units.
    private mutating func truncate() {
        guard let limit = pending.utf16.index(pending.startIndex, offsetBy: RemoteWebMessage.textLimit - sent, limitedBy: pending.endIndex),
              limit < pending.endIndex else { return }
        truncated = true
        // `index(after:)` starts from the character that contains `limit`, so this is that character's start.
        pending = String(pending[..<pending.index(before: pending.index(after: limit))])
    }
    /// Sends the text again from the start: a phone opened the chat or missed a packet.
    public mutating func restart(run: Int, text: String) {
        self = RemoteLiveReply(message: message, run: run, text: text)
    }
    /// The text not sent yet. The last packet of a `finished` message carries `done`: the text up to its end is final.
    public mutating func packets(finished: Bool = false) -> [[String: String]] {
        var result: [[String: String]] = [], rest = Substring(pending)
        let complete = finished && !truncated
        pending = ""
        while !rest.isEmpty || (complete && result.isEmpty) {
            var end = rest.utf16.index(rest.startIndex, offsetBy: Self.packetLimit, limitedBy: rest.endIndex) ?? rest.endIndex
            // Never between the two halves of a surrogate pair.
            if end < rest.endIndex, UTF16.isTrailSurrogate(rest.utf16[end]) { end = rest.utf16.index(before: end) }
            let part = String(rest[..<end])
            result.append(["kind": "text", "message": message, "run": String(run), "at": String(sent), "text": part])
            sent += part.utf16.count
            rest = rest[end...]
        }
        if complete { result[result.count - 1]["done"] = "1" }
        return result
    }
}
