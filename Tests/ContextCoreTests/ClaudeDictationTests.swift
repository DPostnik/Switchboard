import Foundation
import Testing
@testable import ClaudeAdapter
@testable import ContextCore

private final class ScriptedDictationTransport: ClaudeDictationTransport, @unchecked Sendable {
    let events: AsyncStream<ClaudeDictationEvent>
    private let continuation: AsyncStream<ClaudeDictationEvent>.Continuation
    private let lock = NSLock()
    private var texts: [String] = []
    var sent: [String] { lock.withLock { texts } }
    init(_ script: [ClaudeDictationEvent]) {
        (events, continuation) = AsyncStream.makeStream()
        for event in script { continuation.yield(event) }
    }
    func send(text: String) { lock.withLock { texts.append(text) } }
    func close() { continuation.finish() }
}

@Test func claudeDictationRequestNamesSwitchboardAndNotTheCLI() throws {
    let request = ClaudeDictationRequest.make(language: "ru", version: "1.4.0", token: "sk-ant-oat01-x")
    // Query read from Claude Code 2.1.330 (`unr`).
    #expect(request.url?.absoluteString == "wss://api.anthropic.com/api/ws/speech_to_text/voice_stream?encoding=linear16&sample_rate=16000&channels=1&endpointing_ms=300&utterance_end_ms=1000&language=ru&use_conversation_engine=true")
    #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer sk-ant-oat01-x", "User-Agent": "Switchboard/1.4.0"])
}

@Test func claudeDictationAcceptsATokenTheLaunchMarginRejects() throws {
    let now = Date()
    func document(_ expires: Date) -> Data {
        Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","refreshToken":"r","expiresAt":\#(Int(expires.timeIntervalSince1970 * 1000))}}"#.utf8)
    }
    let fiveMinutes = document(now.addingTimeInterval(300))
    #expect(ClaudeBoundaryToken.parse(fiveMinutes, now: now) == .failure(.expiring))
    #expect(try ClaudeBoundaryToken.parse(fiveMinutes, now: now, minimumLifetime: ClaudeDictation.tokenLifetime).get().value == "sk-ant-oat01-x")
    #expect(ClaudeBoundaryToken.parse(document(now.addingTimeInterval(30)), now: now, minimumLifetime: ClaudeDictation.tokenLifetime) == .failure(.expiring))
    #expect(ClaudeBoundaryToken.parse(document(now.addingTimeInterval(-60)), now: now, minimumLifetime: ClaudeDictation.tokenLifetime) == .failure(.expiring))
}

@Test func claudeDictationCheckSendsNoAudioAndReportsTheAnswerAsItIs() async {
    let closed = ScriptedDictationTransport([.opened, .closed(code: 1000)])
    #expect(await ClaudeDictation.check(closed) == .accepted(closeCode: 1000))
    #expect(closed.sent == [#"{"type":"KeepAlive"}"#, #"{"type":"CloseStream"}"#])

    let silent = ScriptedDictationTransport([.opened])
    #expect(await ClaudeDictation.check(silent, deadline: .milliseconds(20)) == .accepted(closeCode: nil))

    let refused = ScriptedDictationTransport([.refused(status: 403, mitigated: true)])
    #expect(await ClaudeDictation.check(refused) == .refused(status: 403, mitigated: true))
    #expect(refused.sent.isEmpty)

    // Frame shapes from the CLI's parser (2.1.330); no frame of the live service is recorded yet.
    let error = ScriptedDictationTransport([.opened, .message(#"{"type":"TranscriptText","data":""}"#), .message(#"{"type":"error","message":"not allowed"}"#)])
    #expect(await ClaudeDictation.check(error) == .serverError("not allowed"))
    #expect(ClaudeDictation.serverError(#"{"type":"TranscriptError","error_code":"E1"}"#) == "E1")
    #expect(ClaudeDictation.serverError("not json") == nil)

    #expect(await ClaudeDictation.check(ScriptedDictationTransport([.failed("offline")])) == .failed("offline"))
}

@Test func claudeDictationCheckTextsExistInBothLanguagesAndTheLogHoldsNoServerText() {
    let cases: [ClaudeDictationCheck] = [.accepted(closeCode: nil), .accepted(closeCode: 1000), .serverError("secret words"), .refused(status: 403, mitigated: true),
                                         .failed("offline"), .signInMissing, .signInExpired]
    for item in cases {
        let russian = item.description(language: .russian), english = item.description(language: .english)
        #expect(!russian.isEmpty && !english.isEmpty && russian != english)
    }
    #expect(ClaudeDictationCheck.refused(status: 403, mitigated: true).description(language: .english) == "The service refused the connection: HTTP 403. Cloudflare protection stopped the request.")
    #expect(ClaudeDictationCheck.serverError("secret words").logLine == "server_error")
    #expect(ClaudeDictationCheck.refused(status: 403, mitigated: false).logLine == "refused status=403 mitigated=false")
}
