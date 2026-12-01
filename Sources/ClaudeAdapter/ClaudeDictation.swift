import Foundation
import os
import ContextCore

// Voice dictation through the speech service behind Claude Code's `/voice` (user decision 2026-12-01; PERMISSIONS.md,
// section 4). The contract is internal to Claude Code and was read from the 2.1.330 binary: its `dictate` control
// request answers only the VS Code extension behind a flag, so the app opens the service's WebSocket itself.
// The app profile's access token is read here, put into one upgrade request and dropped. It never leaves this module
// and is never logged (invariant 11). Switchboard names itself: no CLI `User-Agent`, no `x-app: cli`.
// Nothing here is retried: a refusal or a failure is reported as it is (invariant 13).

private let dictationLog = Logger(subsystem: "local.daniil.switchboard", category: "dictation")

enum ClaudeDictationRequest {
    /// The CLI's own stream settings (2.1.330): 16 kHz mono PCM16, 300 ms endpointing, 1 s utterance end.
    static func make(language: String, version: String, token: String) -> URLRequest {
        var components = URLComponents(string: "wss://api.anthropic.com/api/ws/speech_to_text/voice_stream")!
        components.queryItems = [("encoding", "linear16"), ("sample_rate", "16000"), ("channels", "1"), ("endpointing_ms", "300"),
                                 ("utterance_end_ms", "1000"), ("language", language), ("use_conversation_engine", "true")]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        var request = URLRequest(url: components.url!, timeoutInterval: 10)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("Switchboard/" + version, forHTTPHeaderField: "User-Agent")
        return request
    }
}

enum ClaudeDictationEvent: Equatable, Sendable {
    case opened
    /// A JSON text frame of the service.
    case message(String)
    case closed(code: Int)
    /// The service answered the upgrade with an HTTP status instead of accepting it.
    case refused(status: Int, mitigated: Bool)
    case failed(String)
}

/// One connection to the speech service. `events` ends after `closed`, `refused`, `failed` or `close()`.
protocol ClaudeDictationTransport: Sendable {
    var events: AsyncStream<ClaudeDictationEvent> { get }
    func send(text: String)
    func close()
}

final class ClaudeDictationSocket: NSObject, ClaudeDictationTransport, URLSessionWebSocketDelegate, @unchecked Sendable {
    let events: AsyncStream<ClaudeDictationEvent>
    private let continuation: AsyncStream<ClaudeDictationEvent>.Continuation
    // Set once in `init`; the session keeps its delegate until it is invalidated in `end`.
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!

    init(request: URLRequest) {
        (events, continuation) = AsyncStream.makeStream()
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.resume()
    }

    // A failed send ends the connection, which the delegate reports.
    func send(text: String) { task.send(.string(text)) { _ in } }
    func close() { task.cancel(with: .normalClosure, reason: nil); end(nil) }

    private func end(_ event: ClaudeDictationEvent?) {
        if let event { continuation.yield(event) }
        continuation.finish(); session.finishTasksAndInvalidate()
    }
    private func receive() {
        task.receive { [weak self] result in
            // The close and the failure arrive through the delegate.
            guard let self, case .success(let message) = result else { return }
            if case .string(let text) = message { continuation.yield(.message(text)) }
            receive()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        continuation.yield(.opened); receive()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        end(.closed(code: closeCode.rawValue))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            end(.refused(status: response.statusCode, mitigated: response.value(forHTTPHeaderField: "cf-mitigated") != nil))
        } else if let error = error as NSError? {
            end(.failed("\(error.localizedDescription) (\(error.domain) \(error.code))"))
        } else {
            end(.closed(code: (task as? URLSessionWebSocketTask)?.closeCode.rawValue ?? 0))
        }
    }
}

/// The result of one connection check, shown to the user as it is.
public enum ClaudeDictationCheck: Equatable, Sendable {
    /// The service accepted the upgrade. `closeCode` is nil when the connection stayed open until the deadline.
    case accepted(closeCode: Int?)
    case serverError(String)
    case refused(status: Int, mitigated: Bool)
    case failed(String)
    case signInMissing
    case signInExpired

    public func description(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .accepted(nil): L10n.text("Сервис принял соединение.", "The service accepted the connection.", language: language)
        case .accepted(let code?): L10n.text("Сервис принял соединение и закрыл его с кодом \(code).",
                                             "The service accepted the connection and closed it with code \(code).", language: language)
        case .serverError(let message): L10n.text("Сервис ответил ошибкой: \(message)", "The service answered with an error: \(message)", language: language)
        case .refused(let status, let mitigated):
            L10n.text("Сервис отказал в соединении: HTTP \(status).", "The service refused the connection: HTTP \(status).", language: language)
                + (mitigated ? L10n.text(" Запрос остановила защита Cloudflare.", " Cloudflare protection stopped the request.", language: language) : "")
        case .failed(let detail): L10n.text("Не удалось подключиться: \(detail)", "Could not connect: \(detail)", language: language)
        case .signInMissing: L10n.text("Вход в Claude в профиле приложения не найден. Войди в Claude в настройках, на вкладке «Аккаунты».",
                                       "The app profile's Claude sign-in was not found. Sign in to Claude in Settings, on the Accounts tab.", language: language)
        case .signInExpired: L10n.text("Срок входа в Claude истёк или скоро истечёт. Отправь сообщение в чате Claude, чтобы CLI обновил вход, и повтори проверку.",
                                       "The Claude sign-in has expired or expires soon. Send a message in a Claude chat so the CLI renews it, then check again.", language: language)
        }
    }
    /// States and codes only; the service's own error text stays out of the log.
    var logLine: String {
        switch self {
        case .accepted(let code): "accepted close=\(code.map(String.init) ?? "none")"
        case .serverError: "server_error"
        case .refused(let status, let mitigated): "refused status=\(status) mitigated=\(mitigated)"
        case .failed(let detail): "failed \(detail)"
        case .signInMissing: "sign_in_missing"
        case .signInExpired: "sign_in_expired"
        }
    }
}

public enum ClaudeDictation {
    static let keepAlive = #"{"type":"KeepAlive"}"#
    static let closeStream = #"{"type":"CloseStream"}"#
    /// After `CloseStream` the CLI waits at most this long for the last words (2.1.330: `safety: 5000`).
    static let finalizeDeadline: Duration = .seconds(5)
    /// A dictation is short and the app never refreshes the token, so the launch margin of 10 minutes does not apply.
    static let tokenLifetime: TimeInterval = 60

    /// Opens one connection without audio and reports how the service answered. `home` is the app's Claude home.
    public static func checkConnection(home: URL, language: String, version: String) async -> ClaudeDictationCheck {
        let result: ClaudeDictationCheck
        // `security` blocks until it exits.
        switch await Task.detached(operation: { ClaudeKeychainTokenSource().token(home: home, minimumLifetime: tokenLifetime) }).value {
        case .failure(.missing): result = .signInMissing
        case .failure(.expiring): result = .signInExpired
        case .success(let token):
            result = await check(ClaudeDictationSocket(request: ClaudeDictationRequest.make(language: language, version: version, token: token.value)))
        }
        dictationLog.notice("check: \(result.logLine, privacy: .public)")
        return result
    }

    static func check(_ transport: any ClaudeDictationTransport, deadline: Duration = finalizeDeadline) async -> ClaudeDictationCheck {
        var accepted = false, timer: Task<Void, Never>?
        defer { timer?.cancel(); transport.close() }
        for await event in transport.events {
            switch event {
            case .opened:
                accepted = true
                transport.send(text: keepAlive); transport.send(text: closeStream)
                timer = Task { if (try? await Task.sleep(for: deadline)) != nil { transport.close() } }
            case .message(let text): if let error = serverError(text) { return .serverError(error) }
            case .closed(let code): return .accepted(closeCode: code)
            case .refused(let status, let mitigated): return .refused(status: status, mitigated: mitigated)
            case .failed(let detail): return .failed(detail)
            }
        }
        return accepted ? .accepted(closeCode: nil) : .failed(L10n.text("соединение закрыто до ответа сервиса", "the connection closed before the service answered"))
    }

    /// The text of an `error` or `TranscriptError` frame (2.1.330: `message`; `description`, else `error_code`).
    static func serverError(_ frame: String) -> String? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(frame.utf8)) else { return nil }
        switch json["type"].string {
        case "error": return json["message"].string ?? "error"
        case "TranscriptError": return json["description"].string ?? json["error_code"].string ?? "TranscriptError"
        default: return nil
        }
    }
}
