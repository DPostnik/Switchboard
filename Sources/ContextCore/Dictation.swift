import Foundation

/// What a running dictation reports to the app. The speech service behind it belongs to an adapter.
public enum DictationEvent: Equatable, Sendable {
    /// The words of the current phrase. Until `final`, each event replaces the one before it.
    case transcript(String, final: Bool)
    /// The dictation is over; a reason is text for the user, nil is a normal end.
    case ended(String?)
}

public protocol DictationSession: Sendable {
    /// Ends after `ended`.
    var events: AsyncStream<DictationEvent> { get }
    /// 16 kHz mono PCM16, little-endian.
    func send(audio: Data)
    /// No more audio: the service sends the last words, then the session ends.
    func finish()
    func cancel()
}

/// A dictation that could not start, with text for the user.
public struct DictationFailure: Error, Equatable, Sendable {
    public let message: String
    public init(message: String) { self.message = message }
}

/// Sliding tail of words spoken in one dictation, split into committed phrases and the live interim phrase.
public struct DictationPreview: Equatable, Sendable {
    public struct Tail: Equatable, Sendable {
        public let committed: String
        public let interim: String
        public let truncated: Bool
        public init(committed: String, interim: String, truncated: Bool) {
            self.committed = committed
            self.interim = interim
            self.truncated = truncated
        }
    }

    /// Bounds stored history so a long dictation stays light in memory and layout.
    public static let maxCharacters = 220

    public private(set) var committed = ""
    public private(set) var interim = ""
    private var trimmed = false

    public init() {}

    public var isEmpty: Bool { committed.isEmpty && interim.isEmpty }

    public mutating func update(_ text: String, final: Bool) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if final {
            if !words.isEmpty {
                let joined = committed.isEmpty ? words : committed + " " + words
                let (kept, didTrim) = Self.trimTail(joined, limit: Self.maxCharacters)
                committed = kept
                if didTrim { trimmed = true }
            }
            interim = ""
        } else {
            interim = words
        }
    }

    public mutating func reset() {
        committed = ""
        interim = ""
        trimmed = false
    }

    /// Returns the recent spoken tail within `limit` characters, preferring word boundaries.
    public func tail(limit: Int = maxCharacters) -> Tail {
        guard limit > 0 else { return Tail(committed: "", interim: "", truncated: !isEmpty || trimmed) }
        if interim.count > limit {
            let (keptInterim, _) = Self.trimTail(interim, limit: limit)
            return Tail(committed: "", interim: keptInterim, truncated: true)
        }
        guard !committed.isEmpty else {
            return Tail(committed: "", interim: interim, truncated: trimmed)
        }
        let budget = interim.isEmpty ? limit : limit - interim.count - 1
        if budget <= 0 {
            return Tail(committed: "", interim: interim, truncated: true)
        }
        let (keptCommitted, didTrim) = Self.trimTail(committed, limit: budget)
        return Tail(committed: keptCommitted, interim: interim, truncated: trimmed || didTrim)
    }

    private static func trimTail(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        let start = text.index(text.endIndex, offsetBy: -limit)
        let suffix = text[start...]
        // Prefer starting on a full word unless the whole suffix is one word.
        if start > text.startIndex, !text[text.index(before: start)].isWhitespace,
           let space = suffix.firstIndex(where: \.isWhitespace) {
            let afterSpace = suffix.index(after: space)
            if afterSpace < suffix.endIndex {
                return (String(suffix[afterSpace...]), true)
            }
        }
        return (String(suffix).trimmingCharacters(in: .whitespaces), true)
    }
}
