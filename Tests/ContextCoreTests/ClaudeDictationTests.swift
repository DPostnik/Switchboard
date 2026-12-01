import Foundation
import Testing
@testable import ClaudeAdapter
@testable import ContextCore

private final class ScriptedDictationTransport: ClaudeDictationTransport, @unchecked Sendable {
    let events: AsyncStream<ClaudeDictationEvent>
    private let continuation: AsyncStream<ClaudeDictationEvent>.Continuation
    private let lock = NSLock()
    private var texts: [String] = [], frames: [Data] = [], isClosed = false
    var sent: [String] { lock.withLock { texts } }
    var audio: [Data] { lock.withLock { frames } }
    var closed: Bool { lock.withLock { isClosed } }
    init(_ script: [ClaudeDictationEvent]) {
        (events, continuation) = AsyncStream.makeStream()
        for event in script { continuation.yield(event) }
    }
    func send(text: String) { lock.withLock { texts.append(text) } }
    func send(audio: Data) { lock.withLock { frames.append(audio) } }
    func close() { lock.withLock { isClosed = true }; continuation.finish() }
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
                                         .failed("offline"), .closed(code: 1011), .signInMissing, .signInExpired]
    for item in cases {
        let russian = item.description(language: .russian), english = item.description(language: .english)
        #expect(!russian.isEmpty && !english.isEmpty && russian != english)
    }
    #expect(ClaudeDictationCheck.refused(status: 403, mitigated: true).description(language: .english) == "The service refused the connection: HTTP 403. Cloudflare protection stopped the request.")
    #expect(ClaudeDictationCheck.serverError("secret words").logLine == "server_error")
    #expect(ClaudeDictationCheck.refused(status: 403, mitigated: false).logLine == "refused status=403 mitigated=false")
}

@Test func claudeDictationKeytermsFollowTheCLIFilter() throws {
    // Cyrillic cannot travel in the header, so such a term is dropped whole.
    #expect(ClaudeDictationRequest.keytermsHeader(["Switchboard", "мой проект", "a,b", "Switchboard", " voice  input "]) == "Switchboard,a b,voice input")
    #expect(ClaudeDictationRequest.keytermsHeader(["проект"]) == nil)
    let long = try #require(ClaudeDictationRequest.keytermsHeader((0..<300).map { "term-\($0)-xx" }))
    #expect(long.count <= 1024 && !long.hasSuffix(","))
    #expect(ClaudeDictationRequest.keyterms(project: "codex-headroom-client", branch: "feature/voiceDictation-v2") == ["codex-headroom-client", "feature", "voice", "Dictation"])
    #expect(ClaudeDictationRequest.keyterms(project: "ab", branch: nil).isEmpty)
    let request = ClaudeDictationRequest.make(language: "ru", keyterms: ["Switchboard", "main"], version: "1.4.0", token: "t")
    #expect(request.value(forHTTPHeaderField: "x-config-keyterms") == "Switchboard,main")
}

private let quickTiming = ClaudeDictationSession.Timing(keepAlive: .seconds(60), noData: .milliseconds(30), safety: .seconds(5))

@Test func claudeDictationSessionReplacesThePhraseUntilTheServiceEndsIt() async {
    // Frame shapes from the CLI's parser (2.1.330).
    let transport = ScriptedDictationTransport([
        .opened, .message(#"{"type":"TranscriptText","data":"при"}"#), .message(#"{"type":"TranscriptInterim","data":"привет мир"}"#),
        .message(#"{"type":"TranscriptEndpoint"}"#), .message(#"{"type":"TranscriptText","data":""}"#), .message(#"{"type":"TranscriptText","data":"вторая"}"#)])
    let session = ClaudeDictationSession(transport: transport, timing: quickTiming)
    var events = session.events.makeAsyncIterator()
    #expect(await events.next() == .transcript("при", final: false))
    #expect(await events.next() == .transcript("привет мир", final: false))
    #expect(await events.next() == .transcript("привет мир", final: true))
    #expect(await events.next() == .transcript("вторая", final: false))
    session.send(audio: Data([1, 2]))
    session.finish()
    // The service stays silent after CloseStream: the words it did not end are kept and the dictation ends normally.
    #expect(await events.next() == .transcript("вторая", final: true))
    #expect(await events.next() == .ended(nil))
    #expect(await events.next() == nil)
    #expect(transport.sent == [#"{"type":"KeepAlive"}"#, #"{"type":"CloseStream"}"#])
    #expect(transport.audio == [Data([1, 2])] && transport.closed)
}

@Test func claudeDictationSessionEndsWithTheServiceAnswerAndKeepsTheWords() async {
    let failing = ClaudeDictationSession(transport: ScriptedDictationTransport([
        .opened, .message(#"{"type":"TranscriptText","data":"слова"}"#), .message(#"{"type":"error","message":"boom"}"#)]), timing: quickTiming)
    var events = failing.events.makeAsyncIterator()
    #expect(await events.next() == .transcript("слова", final: false))
    #expect(await events.next() == .transcript("слова", final: true))
    #expect(await events.next() == .ended(ClaudeDictationCheck.serverError("boom").description()))

    let refused = ClaudeDictationSession(transport: ScriptedDictationTransport([.refused(status: 401, mitigated: false)]), timing: quickTiming)
    var refusal = refused.events.makeAsyncIterator()
    #expect(await refusal.next() == .ended(ClaudeDictationCheck.refused(status: 401, mitigated: false).description()))

    let dropped = ClaudeDictationSession(transport: ScriptedDictationTransport([.opened, .closed(code: 1011)]), timing: quickTiming)
    var drop = dropped.events.makeAsyncIterator()
    #expect(await drop.next() == .ended(ClaudeDictationCheck.closed(code: 1011).description()))
}
