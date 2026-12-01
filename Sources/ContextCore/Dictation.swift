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
